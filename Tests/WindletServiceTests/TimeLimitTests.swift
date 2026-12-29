import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// A session that has run out can do nothing any more, not even between two cycles and not even in
/// the middle of a decision. Only returning the fans never asks for the time.
@Suite struct TimeLimitTests {
    // MARK: - The rule

    private func expiry(leaseEnds: Double, limit: Double?, at now: Double) -> Session.Expiry? {
        Session(
            id: UUID(), owner: Peer(role: .app, user: 501), startedAt: .seconds(0), policy: .standard,
            endsAt: limit.map(MonotonicInstant.seconds), leaseEndsAt: .seconds(leaseEnds)
        ).expiry(at: .seconds(now))
    }

    @Test func aSessionEndsExactlyAtItsLimit() {
        #expect(expiry(leaseEnds: 100, limit: 60, at: 59.999) == nil)
        #expect(expiry(leaseEnds: 100, limit: 60, at: 60) == .init(reason: .timeLimit, since: .seconds(60)))
        #expect(expiry(leaseEnds: 100, limit: 60, at: 60.001) == .init(reason: .timeLimit, since: .seconds(60)))
        #expect(expiry(leaseEnds: 10, limit: nil, at: 9.999) == nil)
        #expect(expiry(leaseEnds: 10, limit: nil, at: 10) == .init(reason: .leaseExpired, since: .seconds(10)))
        #expect(expiry(leaseEnds: 50, limit: 60, at: 70)?.reason == .leaseExpired, "what ran out first")
        #expect(expiry(leaseEnds: 65, limit: 60, at: 70)?.reason == .timeLimit)
    }

    // MARK: - Messages

    /// Milliseconds before, at and after the limit. No cycle runs in between.
    @Test(arguments: [-1, 0, 1])
    func aLimitThatHasPassedCannotBeChanged(offset: Int) async throws {
        for change in [TimeLimitChange.remove, .set(3600), .keep] {
            let session = SimulatedSession()
            await session.start()
            let grant = try await session.begin(.target(70), timeLimit: 60)
            let limit = session.mac.elapsed + .seconds(60)
            await session.run(for: .seconds(59.5))
            let cycles = await session.timeline.count
            session.mac.advance(by: limit + .milliseconds(offset) - session.mac.elapsed)
            let reply = await session.send(.update(session: grant.id, policy: .target(70), timeLimit: change))
            #expect(await session.timeline.count == cycles)
            if offset < 0 {
                guard case .status(let report, _) = reply else {
                    Issue.record("still valid, and refused: \(reply)")
                    continue
                }
                #expect(report.session != nil)
            } else {
                #expect(reply == .rejected(.unknownSession))
                #expect(await session.report.session == nil, "it ended, whatever comes later")
                await session.run(for: .seconds(5))
                #expect(await session.report.lastRelease?.reason.code == ReleaseReason.timeLimit.code)
            }
        }
    }

    @Test(arguments: [-1, 0, 1])
    func aLeaseThatHasRunOutCannotBeRenewed(offset: Int) async throws {
        let session = SimulatedSession()
        await session.start()
        let grant = try await session.begin(.target(70))
        let epoch = await session.epoch
        session.mac.advance(by: .seconds(10) + .milliseconds(offset))
        let reply = await session.send(.renew(session: grant.id, sequence: 1, epoch: epoch))
        if offset < 0 {
            #expect(await session.report.session != nil)
        } else {
            #expect(reply == .rejected(.unknownSession))
            #expect(await session.report.session == nil)
        }
    }

    // MARK: - Writes

    enum Limit: CaseIterable { case supervised, ordinary, lease }

    /// Long enough to run from the last cycle past the limit, and short enough that the age of the
    /// decision alone would not stop the next write.
    private static let slowWrite = Duration.seconds(1.5)

    /// The first write of a takeover starts before the end and returns after it. The second fan must
    /// stay with macOS, and the first one has to go back.
    @Test(arguments: Limit.allCases)
    func noTakeoverContinuesPastTheEnd(limit: Limit) async throws {
        let session = SimulatedSession(supervisedLimit: limit == .supervised ? .seconds(61) : nil)
        let mac = session.mac
        await session.start()
        mac.setTemperatures(cpu: 60, gpu: 50)
        let grant = try await session.begin(.target(70), timeLimit: limit == .ordinary ? 61 : nil)
        var end = mac.elapsed + .seconds(61)
        if limit == .lease {
            // The app is heard for the last time one second after a cycle.
            await session.runToNextCycle()
            await session.run(for: .seconds(1))
            await session.hangApp()
            await session.send(.renew(session: grant.id, sequence: 100, epoch: await session.epoch))
            end = mac.elapsed + .seconds(10)
        }
        // Extreme heat leads to a takeover four seconds after it was first seen. That is the last cycle
        // before the end.
        await session.run(for: end - .seconds(6) - mac.elapsed)
        mac.setTemperatures(cpu: 97, gpu: 60)
        mac.configure { $0.writeLatency = Self.slowWrite }
        await session.run(for: .seconds(30)) { $0.lastRelease != nil }

        try expectNothingAfter(end, mac.writes)
        #expect(await session.releaseReasons == [limit == .lease ? .leaseExpired : .timeLimit])
        #expect(await session.takeoverCount == 0)
        #expect(await session.secondsUntilSystem() != nil, "both fans are back, and that is confirmed")
        #expect(mac.macOSHasFans)
    }

    /// The same while steering: the first new speed runs across the limit, the second must not follow.
    @Test func noNewSpeedPastTheEnd() async throws {
        let session = SimulatedSession()
        let mac = session.mac
        await session.start()
        let grant = try await session.begin(.target(70))
        mac.setTemperatures(cpu: 76, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.phase == .active })
        await session.run(for: .seconds(10))
        await session.runToNextCycle()
        await session.send(.update(session: grant.id, policy: .target(70), timeLimit: .set(61)))
        let end = mac.elapsed + .seconds(61)
        await session.run(for: end - .seconds(2) - mac.elapsed)
        let before = mac.writes.count
        mac.setConditions { $0.pressure = .serious }
        mac.configure { $0.writeLatency = Self.slowWrite }
        await session.run(for: .seconds(10)) { $0.lastRelease != nil }

        try expectNothingAfter(end, Array(mac.writes.dropFirst(before)))
        #expect(await session.releaseReasons == [.timeLimit])
        #expect(await session.secondsUntilSystem() != nil)
        #expect(mac.macOSHasFans)
    }

    /// Proves from the times and kinds of the writes that one of them really crossed the limit, that no
    /// other followed, and that the fans were returned afterwards.
    private func expectNothingAfter(_ end: Duration, _ writes: [SimulatedMac.Write]) throws {
        let control = writes.filter { $0.kind != .returnToAutomatic }
        let first = try #require(control.first, "nothing was written, so this proves nothing")
        #expect(first.startedAt < end && first.at > end, "it has to run across the limit: \(first)")
        #expect(control.count == 1, "\(control)")
        #expect(control.allSatisfy { $0.startedAt < end })
        let returned = writes.filter { $0.kind == .returnToAutomatic }
        #expect(Set(returned.map(\.fan)) == [0, 1], "fans that may have been touched are given back")
        #expect(returned.allSatisfy { $0.startedAt >= end })
    }

    /// The write that crosses the limit fails, and so does the way back. That has to stay visible.
    @Test func aFanThatDoesNotComeBackIsReported() async throws {
        let session = SimulatedSession(supervisedLimit: .seconds(61))
        let mac = session.mac
        await session.start()
        mac.setTemperatures(cpu: 60, gpu: 50)
        try await session.begin(.target(70))
        await session.run(for: .seconds(55.5))
        mac.setTemperatures(cpu: 97, gpu: 60)
        mac.configure {
            $0.writeLatency = Self.slowWrite
            $0.ignoresReturnOf = [0]
        }
        #expect(await session.run(for: .seconds(60)) { $0.phase == .unconfirmed })
        #expect(await session.report.lastRelease?.isConfirmed == false)
        #expect(mac.modes == [1, 0])
        #expect(mac.load() != .none)
    }

    // MARK: - The supervised maximum

    @Test func theSupervisedMaximumCountsFromTheStart() async throws {
        let session = SimulatedSession(supervisedLimit: .seconds(1800))
        await session.start()
        let grant = try await session.begin(.target(70))
        let end = session.mac.elapsed + .seconds(1800)
        await session.run(for: .seconds(600))
        for change in [TimeLimitChange.set(1700), .remove, .set(24 * 3600)] {
            await session.send(.update(session: grant.id, policy: .target(72), timeLimit: change))
            let remaining = try #require(await session.report.session?.secondsRemaining)
            #expect(abs(remaining - 1200) <= 1, "\(change)")
        }
        // Time asleep counts as well.
        await session.sleep(for: .seconds(900))
        await session.run(for: .seconds(5))
        #expect(abs(try #require(await session.report.session?.secondsRemaining) - 295) <= 2)
        #expect(await session.run(for: .seconds(400)) { $0.session == nil })
        #expect(abs((session.mac.elapsed - end).inSeconds) < 0.1)
    }

    /// A shorter limit may be extended again, but never beyond the maximum.
    @Test func aShorterLimitCanBeExtendedUpToTheMaximum() async throws {
        let session = SimulatedSession(supervisedLimit: .seconds(1800))
        await session.start()
        let grant = try await session.begin(.target(70), timeLimit: 300)
        await session.run(for: .seconds(100))
        #expect(abs(try #require(await session.report.session?.secondsRemaining) - 200) <= 1)
        await session.send(.update(session: grant.id, policy: .target(70), timeLimit: .set(600)))
        #expect(abs(try #require(await session.report.session?.secondsRemaining) - 600) <= 1)
        await session.send(.update(session: grant.id, policy: .target(70), timeLimit: .remove))
        #expect(abs(try #require(await session.report.session?.secondsRemaining) - 1700) <= 1)
    }
}
