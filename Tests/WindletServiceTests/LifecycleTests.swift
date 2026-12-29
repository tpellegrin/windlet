import Foundation
import Testing
import os
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Every way a session can end that is not a decision: people, processes, power and time.
@Suite struct LifecycleTests {
    // MARK: - The app goes away

    @Test func quittingReturnsTheFans() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: true))
        #expect(session.mac.macOSHasFans, "written before the reply is sent")
        #expect(await session.report.authority == .returning, "but not claimed before it is confirmed")
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(await session.releaseReasons == [.ownerQuit])
    }

    @Test func aCrashedAppLosesTheFansAtOnce() async throws {
        let session = try await SimulatedSession.inControl()
        await session.crashApp()
        #expect(session.mac.macOSHasFans)
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(await session.releaseReasons == [.ownerDisconnected])
    }

    @Test func aHangingAppLosesTheFansWhenItsLeaseEnds() async throws {
        let session = try await SimulatedSession.inControl()
        await session.hangApp()
        #expect(try #require(await session.secondsUntilSystem()) <= 11)
        #expect(await session.releaseReasons == [.leaseExpired])
        await session.run(for: .seconds(600))
        #expect(await session.takeoverCount == 1)
    }

    /// Once the speed has settled, no write comes along that would notice the end of the lease.
    @Test func aHangingAppLosesSteadyFansToo() async throws {
        let session = try await SimulatedSession.inControl(cpu: 97)
        await session.run(for: .seconds(30))
        let writes = session.mac.writes.count
        await session.run(for: .seconds(12))
        try #require(session.mac.writes.count == writes, "nothing left to adjust")
        await session.hangApp()
        #expect(try #require(await session.secondsUntilSystem()) <= 11)
        #expect(await session.releaseReasons == [.leaseExpired])
    }

    @Test func aHangingAppLosesItsPlaceInTheQueue() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 50, gpu: 45)
        await session.hangApp()
        #expect(await session.run(for: .seconds(11)) { $0.session == nil })
        session.mac.setTemperatures(cpu: 90, gpu: 60)
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.isEmpty, "nobody is there to own the fans")
    }

    @Test func aLateRenewalDoesNotReviveASession() async throws {
        let session = SimulatedSession()
        await session.start()
        let grant = try await session.begin(.target(70))
        let renewal = ServiceCommand.renew(session: grant.id, sequence: 1, epoch: await session.epoch)
        // No tick notices the end of the lease before the renewal arrives.
        session.mac.advance(by: .seconds(10.5))
        #expect(await session.send(renewal) == .rejected(.unknownSession))
        #expect(await session.report.session == nil)
    }

    /// The first write is slow. By the time it returns, the rest of the decision is out of date.
    @Test(arguments: [(3.0, ReleaseReason.timeGap), (12.0, .leaseExpired)])
    func aDecisionThatTakesTooLongIsNotFinished(writeSeconds: Double, reason: ReleaseReason) async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        session.mac.configure { $0.writeLatency = .seconds(writeSeconds) }
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease != nil })
        #expect(session.mac.writes.first?.kind == .takeControl)
        #expect(session.mac.onlyReturnedFans(after: 1))
        #expect(await session.releaseReasons == [reason])
        #expect(await session.secondsUntilSystem() != nil)
        #expect(session.mac.macOSHasFans)
    }

    @Test func aTimeLimitEndsTheSession() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70), timeLimit: 120)
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        #expect(await session.report.session?.secondsRemaining != nil)
        #expect(await session.run(for: .seconds(121)) { $0.authority == .macOS })
        #expect(await session.elapsed.inSeconds <= 121.5)
        #expect(await session.releaseReasons == [.timeLimit])
        #expect(await session.report.lastRelease?.isFault == false)
    }

    // MARK: - Another user

    @Test func switchingUsersEndsTheSession() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.setConditions { $0.activeUser = 502 }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(await session.releaseReasons == [.userSwitched])

        // The person now at the screen can start their own session; the first one cannot.
        let request = ServiceCommand.begin(BeginSession(policy: .target(70), epoch: await session.epoch))
        #expect(await session.send(request) == .rejected(.notActiveUser))
        let other = Peer(role: .app, user: 502)
        guard case .began = await session.send(request, from: other) else {
            Issue.record("the active user should be able to start")
            return
        }
    }

    /// The app of the user who left may be suspended. The service must not depend on hearing from it.
    @Test func switchingUsersEndsTheSessionOfASilentAppToo() async throws {
        let session = try await SimulatedSession.inControl()
        await session.hangApp()
        session.mac.setConditions { $0.activeUser = 502 }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(await session.releaseReasons == [.userSwitched])
    }

    @Test func nobodyAtTheScreenMeansNoControl() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.setConditions { $0.activeUser = nil }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
    }

    // MARK: - Sleep and wake

    @Test func returnsTheFansBeforeSleepAndStartsFreshAfterwards() async throws {
        let session = try await SimulatedSession.inControl()
        await session.sleep(for: .seconds(8 * 3600))
        #expect(await session.releaseReasons == [.systemSleep])
        #expect(session.mac.macOSHasFans)
        #expect(await session.report.session != nil, "the session stays armed across sleep")

        let writes = session.mac.writes.count
        await session.run(for: .seconds(15))
        #expect(session.mac.writes.count == writes, "heat must be sustained again, from the beginning")
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
        #expect(await session.service.heartbeat.stall() == nil, "time asleep is not a stall")
    }

    @Test func neverTakesOverWhileFallingAsleep() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        await session.run(for: .seconds(18))
        await session.service.prepareForSleep()
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.isEmpty)
    }

    /// The system may sleep without a warning that reached the service.
    @Test func aSuddenGapReleasesInsteadOfContinuing() async throws {
        let session = try await SimulatedSession.inControl()
        let writes = session.mac.writes.count
        session.mac.sleep(for: .seconds(3600))
        await session.service.tick()
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.onlyReturnedFans(after: writes))
    }

    // MARK: - The service goes away

    @Test func aRestartedServiceReturnsTheFansOfTheOneBefore() async throws {
        let session = try await SimulatedSession.inControl()
        #expect(session.mac.modes == [1, 1])
        await session.restartService()
        #expect(session.mac.macOSHasFans)
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(await session.report.session == nil, "a restart never resumes control")
        #expect(await session.report.lastRelease?.reason.code == ReleaseReason.recoveredAfterRestart.code)
        #expect(session.mac.load() == .none)
        await session.run(for: .seconds(600))
        #expect(await session.takeoverCount == 1)
    }

    @Test func aRestartWithNothingToCleanUpWritesNothing() async throws {
        let session = SimulatedSession()
        await session.start()
        await session.restartService()
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.isEmpty)
    }

    @Test func aRecordWithoutForcedFansIsSimplyCleared() async throws {
        // The service died after writing its record and before touching a fan.
        let session = SimulatedSession()
        let fans = [FanID(0), FanID(1)]
        session.mac.setStoredOwnership(.record(OwnershipRecord(bootSession: SimulatedMac.bootSession, fans: fans)))
        await session.start()
        #expect(session.mac.load() != .none, "one look is no confirmation")
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.load() == .none)
        #expect(session.mac.writes.isEmpty)
    }

    @Test func aRecordFromAnEarlierBootIsNotActedOn() async {
        let session = SimulatedSession()
        session.mac.takeFansElsewhere(rpm: 3000)
        session.mac.setStoredOwnership(.record(OwnershipRecord(bootSession: "earlier", fans: [FanID(0), FanID(1)])))
        await session.start()
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.isEmpty, "those fans belong to someone else")
        #expect(session.mac.load() == .none)
        #expect(await session.report.authority == .otherController)
    }

    @Test func anUnreadableRecordIsTreatedAsOwnership() async throws {
        let session = SimulatedSession()
        session.mac.takeFansElsewhere(rpm: 3000)
        session.mac.setStoredOwnership(.unreadable)
        await session.start()
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.load() == .none)
    }

    @Test func anUnreadableRecordWaitsForTheHardware() async throws {
        let session = SimulatedSession()
        session.mac.takeFansElsewhere(rpm: 3000)
        session.mac.setStoredOwnership(.unreadable)
        session.mac.configure { $0.isUnreachable = true }
        await session.start()
        await session.run(for: .seconds(120))
        #expect(session.mac.load() == .unreadable, "nothing was confirmed, so nothing is forgotten")
        #expect(await session.report.authority == .unconfirmed, "and it stays visible")
        #expect(await session.report.isControlAvailable == false)

        session.mac.configure { $0.isUnreachable = false }
        #expect(try #require(await session.secondsUntilSystem()) <= 4)
        #expect(session.mac.load() == .none)
    }

    @Test func noRecordNoTakeover() async throws {
        let session = SimulatedSession()
        session.mac.setStoredOwnership(.none, isWritable: false)
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        await session.run(for: .seconds(120))
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.session == nil)
        #expect(await session.report.lastRelease?.reason.code == ReleaseReason.recordKeepingFailed.code)
    }

    @Test func stoppingTheServiceReturnsTheFansFirst() async throws {
        let session = try await SimulatedSession.inControl()
        await session.service.stop()
        #expect(await !session.service.isHandedOver)
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(await session.service.isHandedOver)
        await #expect(throws: Rejection.self) { try await session.begin(.target(70)) }
    }

    // MARK: - The control loop itself is stuck

    @Test(.timeLimit(.minutes(1)))
    func aBlockedLoopIsNoticedFromOutside() async throws {
        let session = try await SimulatedSession.inControl()
        let service = await session.service
        let mac = session.mac
        #expect(service.heartbeat.stall() == nil)

        let unblock = mac.blockCalls()
        let blockedTick = Task { await service.tick() }
        while mac.blockedCalls == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let writes = mac.writes.count

        // The control queue is truly blocked in a call. Supervision must not depend on it.
        let stall = OSAllocatedUnfairLock<Duration?>(initialState: nil)
        let supervisor = Supervisor(heartbeat: service.heartbeat, checkEvery: 0.002) { silence in
            stall.withLock { $0 = silence }
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(stall.withLock { $0 } == nil, "no false alarm within the limit")
        mac.advance(by: .seconds(11))
        while stall.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(1)) }
        withExtendedLifetime(supervisor) {}

        let report = service.board.report()
        #expect(report.message.code == "not-responding", "clients are told, although the loop cannot answer")
        #expect(report.authority == .unknown)

        // If the call returns after all, its outcome is too old to act on.
        unblock()
        _ = await blockedTick.value
        #expect(mac.onlyReturnedFans(after: writes))
        #expect(mac.macOSHasFans)
    }

    /// What the supervisor's exit leads to: a new process that finds the record.
    @Test func aKilledServiceIsCleanedUpByItsSuccessor() async throws {
        let session = try await SimulatedSession.inControl()
        let old = await session.service
        await session.restartService()
        #expect(await session.secondsUntilSystem() != nil)
        // The old instance is still alive here only because the test cannot kill it.
        withExtendedLifetime(old) {}
    }
}
