import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// The Mac really sleeps, which is more than a closed lid or a dark display. Nothing runs, and
/// afterwards nothing from before can be taken for granted.
@Suite struct SleepTests {
    /// Adaptive is armed on a Mac that is about to be extremely hot. Four seconds of that are enough for
    /// a takeover, less than half of the ten seconds the app gets to report back after a wake.
    private func armedAndHot() async throws -> SimulatedSession {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        await session.run(for: .seconds(4))
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        return session
    }

    // MARK: - Without a warning before sleep

    /// macOS refused to announce sleep. Nobody would return the fans in time, so nobody may take them.
    @Test func withoutAWarningThereIsNoTakeover() async throws {
        let mac = SimulatedMac()
        let service = mac.makeService(needsSleepWarnings: true)
        let app = Peer(role: .app, user: SimulatedMac.user)
        await service.start()
        await service.peerConnected(app)
        func begin() async -> ServiceReply {
            guard case .status(let report, _) = service.board.reply(to: app) else { return .rejected(.malformed) }
            return await service.handle(
                ServiceRequest(.begin(BeginSession(policy: .target(70), epoch: report.epoch))), from: app
            )
        }
        await service.setSleepWarnings(areAvailable: false)
        await service.tick()
        #expect(service.board.report().controlBlockers.map(\.code) == ["no-sleep-warning"])
        guard case .rejected(.controlUnavailable(let blockers)) = await begin() else {
            Issue.record("nothing may start without the warning")
            return
        }
        #expect(blockers.map(\.code) == ["no-sleep-warning"])

        // Everything else goes on.
        #expect(service.board.report().authority == .macOS)
        #expect(service.board.report().hottest != nil)
        guard case .status = await service.handle(ServiceRequest(.release(quitting: false)), from: app) else {
            Issue.record("returning to System always works")
            return
        }

        await service.setSleepWarnings(areAvailable: true)
        guard case .began = await begin() else {
            Issue.record("with the warning it works")
            return
        }
        await service.setSleepWarnings(areAvailable: false)
        #expect(await service.session == nil, "and it ends as soon as the warning is gone")
    }

    /// A previous instance left the fans forced. Returning them does not depend on sleep warnings.
    @Test func withoutAWarningRecoveryStillWorks() async throws {
        let session = try await SimulatedSession.inControl()
        #expect(session.mac.modes == [1, 1])
        let next = session.mac.makeService(needsSleepWarnings: true)
        await next.setSleepWarnings(areAvailable: false)
        await next.start()
        #expect(session.mac.macOSHasFans)
        while await !next.isHandedOver { session.mac.advance(by: await next.tick()) }
        #expect(next.board.report().authority == .macOS)
        #expect(session.mac.load() == .none)
    }

    // MARK: - Hot after a wake

    @Test func wakingUpHotNeedsTheApp() async throws {
        let session = try await armedAndHot()
        await session.hangApp()
        await session.sleep(for: .seconds(3600))

        // The dangerous state: armed, extremely hot, and the lease still runs for many seconds.
        let wake = session.mac.elapsed
        await session.run(for: .seconds(0.1))
        #expect(await session.report.session != nil)
        #expect(await session.report.message.code == "waiting-for-app")
        await session.run(for: .seconds(9))
        #expect(await session.report.session != nil)
        let hot = await session.timeline.filter { $0.at + .seconds(1000) >= wake && ($0.report.hottest?.celsius ?? 0) >= 95 }
        #expect(try #require(hot.last).at - (try #require(hot.first).at) > .seconds(4))

        #expect(session.mac.writes.isEmpty)
        #expect(await session.takeoverCount == 0)
        await session.run(for: .seconds(120))
        #expect(await session.report.session == nil)
        #expect(await session.report.lastRelease?.reason.code == ReleaseReason.leaseExpired.code)
        #expect(session.mac.writes.isEmpty)
    }

    /// The same Mac with an app that works. Control comes back, and only after a wait of its own.
    @Test func aWorkingAppGetsItsSessionBack() async throws {
        let session = try await armedAndHot()
        await session.sleep(for: .seconds(3600))
        let wake = session.mac.elapsed
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
        #expect(((4.0)...8).contains((session.mac.elapsed - wake).inSeconds), "\((session.mac.elapsed - wake).inSeconds)")
        let first = try #require(session.mac.writes.first)
        #expect(first.kind == .takeControl)
        #expect(first.startedAt - wake >= .seconds(4), "heat from before sleep does not count")
    }

    // MARK: - Messages from before

    /// Sent before sleep and delivered after it. It proves that the app worked an hour ago.
    @Test func aSignOfLifeFromBeforeSleepDoesNotCount() async throws {
        let session = SimulatedSession()
        await session.start()
        let grant = try await session.begin(.target(70))
        await session.run(for: .seconds(4))
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        let old = await session.epoch
        await session.hangApp()
        await session.sleep(for: .seconds(3600))
        for sequence in 100..<104 {
            let renewal = ServiceCommand.renew(session: grant.id, sequence: UInt64(sequence), epoch: old)
            #expect(await session.send(renewal) == .rejected(.superseded))
            await session.run(for: .seconds(2))
        }
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.message.code == "waiting-for-app")

        // What was sent after this wake counts, and opens the way again.
        let fresh = ServiceCommand.renew(session: grant.id, sequence: 200, epoch: await session.epoch)
        guard case .status = await session.send(fresh) else {
            Issue.record("a fresh sign of life has to count")
            return
        }
        #expect(await session.run(for: .seconds(8)) { $0.authority == .windlet })
    }

    @Test func eachWakeAsksAgain() async throws {
        let session = try await armedAndHot()
        var epochs: Set<UInt64> = [try #require(await session.epoch)]
        for _ in 0..<3 {
            await session.sleep(for: .seconds(600))
            epochs.insert(try #require(await session.epoch))
            // Awake just long enough for the app to report back, but not for a takeover.
            await session.run(for: .seconds(3))
            #expect(await session.report.message.code != "waiting-for-app")
        }
        #expect(epochs.count == 4)
        await session.hangApp()
        await session.sleep(for: .seconds(600))
        await session.run(for: .seconds(9))
        #expect(await session.report.session != nil)
        #expect(session.mac.writes.isEmpty, "the answer to an earlier wake says nothing about this one")
    }

    /// macOS may say more than once that the Mac is awake.
    @Test func repeatedNewsOfAWakeIsHarmless() async throws {
        let session = try await armedAndHot()
        await session.sleep(for: .seconds(600))
        await session.run(for: .seconds(2))
        await session.wake()
        await session.wake()
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
        await session.wake()
        #expect(session.mac.macOSHasFans, "no news of sleep came, so the fans go back now")
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
    }

    // MARK: - Work in the background

    /// A sleeping Mac works in the background now and then, for example for a backup, and macOS does not
    /// announce it. The service then runs as well. No deadline counts, so it must not hurry.
    @Test func nothingIsDueInABackgroundWake() async throws {
        let session = try await SimulatedSession.inControl(cpu: 97)
        await session.fallAsleep()
        session.mac.sleep(for: .seconds(600))
        let writes = session.mac.writes.count
        let cycles = await session.timeline.count
        await session.run(for: .seconds(60))
        #expect(await session.timeline.count - cycles <= 31, "one every two seconds, as always")
        #expect(session.mac.writes.count == writes)
        #expect(await session.report.session != nil, "whether it goes on is decided after the wake")
        #expect(session.mac.macOSHasFans)

        await session.wake()
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
    }

    /// The service crashes meanwhile. macOS will not warn the new instance before the Mac goes on sleeping,
    /// so it must not take the fans, whoever starts a session and however hot it is.
    @Test func aServiceStartedInTheBackgroundWaitsForTheFullWake() async throws {
        let session = SimulatedSession()
        await session.start()
        await session.fallAsleep()
        session.mac.sleep(for: .seconds(600))
        await session.restartService()
        // What `PowerEvents` says at once in such a case.
        await session.fallAsleep()

        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(60))
        #expect(try #require(await session.report.hottest).celsius >= 95)
        #expect(await session.report.session != nil)
        #expect(await session.report.message.code == "asleep")
        #expect(session.mac.writes.isEmpty)

        await session.wake()
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
    }

    /// Returning fans never waits, not even if the new instance hears about sleep before anything else.
    @Test func fansGoBackInTheBackgroundToo() async throws {
        let session = try await SimulatedSession.inControl()
        #expect(session.mac.modes == [1, 1])
        let next = session.mac.makeService()
        await next.prepareForSleep()
        await next.start()
        #expect(session.mac.macOSHasFans)
        while await !next.isHandedOver { session.mac.advance(by: await next.tick()) }
        #expect(next.board.report().authority == .macOS)
        #expect(session.mac.load() == .none)
    }

    // MARK: - What changed meanwhile

    @Test func aSessionCanEndWhileTheMacSleeps() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70), timeLimit: 600)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.sleep(for: .seconds(3600))
        #expect(await session.run(for: .seconds(1)) { $0.session == nil })
        #expect(await session.report.lastRelease?.reason.code == ReleaseReason.timeLimit.code)
        await session.run(for: .seconds(120))
        #expect(session.mac.writes.isEmpty)
    }

    enum Change: CaseIterable {
        case moreFans, fewerFans, missingSensor, nothingReadable

        func apply(_ faults: inout SimulatedMac.Faults) {
            switch self {
            case .moreFans: faults.reportedFanCount = 3
            case .fewerFans: faults.reportedFanCount = 1
            case .missingSensor: faults.missingSensors = ["Tp0D"]
            case .nothingReadable: faults.isUnreachable = true
            }
        }
    }

    /// The hardware looks different after the wake. What was known before must not lead to a takeover.
    @Test(arguments: Change.allCases)
    func theHardwareIsLookedUpAgain(change: Change) async throws {
        let session = try await armedAndHot()
        let known = await session.service.inventory
        #expect(known?.fans.count == 2 && known?.missingSensors.isEmpty == true)
        await session.fallAsleep()
        session.mac.sleep(for: .seconds(3600))
        session.mac.configure { change.apply(&$0) }
        await session.wake()
        await session.run(for: .seconds(60))
        #expect(await session.service.inventory != known)
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.controlBlockers.isEmpty == false)

        // It was only a hiccup right after the wake. Nobody has to restart anything.
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.run(for: .seconds(32))
        #expect(await session.service.inventory == known)
        #expect(await session.report.controlBlockers.isEmpty)
    }

    // MARK: - Falling asleep

    private func loop(for session: SimulatedSession) async -> ServiceLoop {
        // Time passes only while somebody waits, and the service gets its cycles meanwhile.
        ServiceLoop(service: await session.service) { _ in await session.run(for: .milliseconds(50)) }
    }

    @Test func macOSWaitsUntilTheReturnIsConfirmed() async throws {
        let session = try await SimulatedSession.inControl()
        let start = session.mac.elapsed
        await loop(for: session).prepareForSleep(atMost: .seconds(10))
        #expect(session.mac.macOSHasFans)
        #expect(await session.service.isHandedOver)
        #expect((session.mac.elapsed - start).inSeconds <= 1)
        #expect(await session.report.session != nil, "the session stays armed")
    }

    @Test func macOSDoesNotWaitForeverForAFanThatStaysOut() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure { $0.ignoresReturnOf = [1] }
        let start = session.mac.elapsed
        await loop(for: session).prepareForSleep(atMost: .seconds(10))
        #expect((10...10.5).contains((session.mac.elapsed - start).inSeconds))
        #expect(session.mac.modes == [0, 1])
        #expect(await !session.service.isHandedOver)

        // The Mac sleeps anyway. Afterwards the return goes on where it was.
        session.mac.sleep(for: .seconds(3600))
        await session.wake()
        session.mac.configure { $0 = SimulatedMac.Faults() }
        #expect(await session.secondsUntilSystem() != nil)
        #expect(await session.takeoverCount == 1)
    }

    /// Windlet only watches such a fan, so there is nothing that macOS could wait for. Otherwise every
    /// sleep would take ten seconds longer while another app has the fans.
    @Test func aContestedFanDoesNotHoldUpSleep() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        session.mac.takeFansElsewhere(rpm: 3000)
        await session.run(for: .seconds(5))
        #expect(await session.report.authority == .unconfirmed)
        let writes = session.mac.writes.count
        let start = session.mac.elapsed
        await loop(for: session).prepareForSleep(atMost: .seconds(10))
        #expect((session.mac.elapsed - start).inSeconds <= 0.1)
        #expect(await !session.service.isHandedOver, "still not settled")
        #expect(await session.service.hasNothingToWaitFor, "and no reason to delay the end of the process")

        session.mac.sleep(for: .seconds(3600))
        await session.wake()
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.count == writes)
        #expect(await session.report.authority == .unconfirmed)
        #expect(session.mac.load() != .none)
    }

    /// A hardware call hangs just when macOS announces sleep. The answer must not depend on it.
    @Test(.timeLimit(.minutes(1)))
    func aStuckCallDoesNotKeepTheMacAwake() async throws {
        let session = try await SimulatedSession.inControl()
        let service = await session.service
        let unblock = session.mac.blockCalls()
        let stuck = Task { await service.tick() }
        while session.mac.blockedCalls == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let start = session.mac.elapsed
        let mac = session.mac
        await ServiceLoop(service: service) { mac.advance(by: $0) }.prepareForSleep(atMost: .seconds(10))
        #expect((10...10.5).contains((session.mac.elapsed - start).inSeconds))
        unblock()
        _ = await stuck.value
    }
}
