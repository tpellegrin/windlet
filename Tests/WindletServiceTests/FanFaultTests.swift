import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// An accepted write proves nothing. These fans say yes and do something else.
@Suite struct FanFaultTests {
    private func hotSession() async throws -> SimulatedSession {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        return session
    }

    /// Scenario: the device accepts the call but discards the target.
    @Test(arguments: [0, 1])
    func detectsADiscardedTarget(fan: Int) async throws {
        let session = try await hotSession()
        session.mac.configure { $0.discardsTargetOf = [fan] }
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease?.isConfirmed == true })
        // The first target may equal what the fan already does. The clock starts with the first
        // write that should have made a difference.
        let ignored = try #require(session.mac.writes.first { write in
            guard case .target(let rpm) = write.kind, write.fan == fan else { return false }
            return abs(rpm - session.mac.targets[fan]) > 5
        })
        #expect((session.mac.elapsed - ignored.at).inSeconds <= 4)
        guard case .fan(FanID(fan), .targetNotKept)? = await session.releaseReasons.first else {
            Issue.record("expected the discarded target to be the reason")
            return
        }
        #expect(session.mac.macOSHasFans)
    }

    /// Scenario: the target reads back correctly but the fan stands still.
    ///
    /// macfan still asked for 5,249 RPM after 30 seconds of this.
    @Test(arguments: [0, 1])
    func detectsAFanThatDoesNotTurn(fan: Int) async throws {
        let session = try await hotSession()
        session.mac.configure { $0.stuckSpeed = [fan: 0] }
        await session.run(for: .seconds(60)) { $0.authority == .windlet }
        #expect(try #require(await session.secondsUntilSystem()) <= 15)
        guard case .fan(FanID(fan), .speedMismatch)? = await session.releaseReasons.first else {
            Issue.record("expected the missing speed to be the reason")
            return
        }
        let writes = session.mac.writes.count
        await session.run(for: .seconds(600))
        #expect(session.mac.writes.count == writes, "no second try on a broken fan")
    }

    @Test func detectsAFanThatStopsLater() async throws {
        let session = try await SimulatedSession.inControl()
        await session.run(for: .seconds(30))
        session.mac.configure { $0.stuckSpeed = [1: 900] }
        #expect(try #require(await session.secondsUntilSystem()) <= 15)
    }

    @Test func givesAStoppedFanTimeToSpinUp() async throws {
        let session = SimulatedSession()
        await session.start()
        #expect(session.mac.speeds == [0, 0])
        // Straight from standstill to maximum, the longest spin-up there is.
        session.mac.setTemperatures(cpu: 52, gpu: 52)
        try await session.begin(.target(70))
        await session.run(for: .seconds(10))
        session.mac.setConditions { $0.pressure = .serious }
        session.mac.setTemperatures(cpu: 90, gpu: 60)
        #expect(await session.run(for: .seconds(30)) { $0.phase == .protecting && $0.fans.allSatisfy { $0.check == "verified" } })
        await session.run(for: .seconds(60))
        #expect(await session.releaseReasons.isEmpty)
        #expect(session.mac.speeds.allSatisfy { $0 > 5000 })
    }

    /// Scenario: the second fan fails partway through takeover.
    @Test func unwindsATakeoverWhenTheSecondFanRefuses() async throws {
        let session = try await hotSession()
        session.mac.configure { $0.refusesControlOf = [1] }
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease != nil && $0.authority == .macOS })
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.targetWrites().isEmpty, "no target is written until both fans are taken")
        #expect(await session.takeoverCount == 0, "a partial takeover is never reported as one")
        #expect(await session.report.phase == .system)
        #expect(await session.report.lastRelease?.isFault == true)
    }

    @Test func unwindsATakeoverThatIsAcceptedButIgnored() async throws {
        let session = try await hotSession()
        session.mac.configure { $0.ignoresControlOf = [1] }
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease?.isConfirmed == true })
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.targetWrites(fan: 1).isEmpty, "a target sent in automatic mode would be overwritten")
        #expect(await session.releaseReasons == [.fan(FanID(1), .modeNotAccepted)])
    }

    @Test func unwindsWhenATargetIsRefused() async throws {
        let session = try await hotSession()
        session.mac.configure { $0.refusesTargetOf = [1] }
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease?.isConfirmed == true })
        #expect(session.mac.macOSHasFans)
    }

    /// Scenario: one release fails. The other fan must still be returned, and nothing may claim success.
    @Test(arguments: [true, false])
    func reportsAReturnThatFails(isRefused: Bool) async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure {
            if isRefused { $0.refusesReturnOf = [1] } else { $0.ignoresReturnOf = [1] }
        }
        await session.send(.release(quitting: false))
        #expect(await session.report.phase == .returning)
        #expect(session.mac.modes[0] == 0, "the healthy fan goes back at once")

        #expect(await session.run(for: .seconds(15)) { $0.phase == .unconfirmed })
        #expect(await session.report.authority == .unconfirmed)
        #expect(await session.report.lastRelease?.isConfirmed == false)
        #expect(await !session.timeline.contains { $0.report.authority == .macOS && $0.at.inSeconds > 30 })

        // No new session until this is resolved, and only so many attempts.
        guard case .rejected(.handoffPending) = await session.send(.begin(BeginSession(policy: .standard, epoch: await session.epoch))) else {
            Issue.record("a new session must wait for the confirmed return")
            return
        }
        await session.run(for: .seconds(3600))
        let writes = session.mac.writes.count
        await session.run(for: .seconds(3600))
        #expect(session.mac.writes.count == writes, "attempts are bounded")
        #expect(await session.report.phase == .unconfirmed, "and the fault stays visible")

        // The way out: the person tries again once the cause is gone.
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.send(.release(quitting: false))
        #expect(try #require(await session.secondsUntilSystem()) <= 2)
        #expect(await session.takeoverCount == 1)
    }

    @Test func recoversOnItsOwnWhenATransientCauseGoesAway() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure { $0.refusesReturnOf = [0, 1] }
        await session.send(.release(quitting: false))
        #expect(await session.run(for: .seconds(15)) { $0.phase == .unconfirmed })
        session.mac.configure { $0 = SimulatedMac.Faults() }
        #expect(try #require(await session.secondsUntilSystem()) <= 35)
    }

    /// Scenario: the firmware, or another app, reclaims a fan.
    @Test func doesNotFightWhoeverReclaimsAFan() async throws {
        let session = try await SimulatedSession.inControl()
        let writes = session.mac.writes.count
        session.mac.reclaimFan(0)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.onlyReturnedFans(after: writes))
        #expect(await session.releaseReasons == [.fan(FanID(0), .controlReclaimed)])
        await session.run(for: .seconds(600))
        #expect(await session.takeoverCount == 1)
    }

    @Test func staysAwayWhileAnotherAppControlsTheFans() async throws {
        let session = try await hotSession()
        session.mac.takeFansElsewhere(rpm: 4000)
        await session.run(for: .seconds(600))
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.authority == .otherController)
        #expect(await session.report.message.code == "other-controller")

        // And it is honest about who has the fans when asked for System.
        await session.send(.release(quitting: false))
        await session.run(for: .seconds(4))
        #expect(await session.report.authority == .otherController)
        #expect(session.mac.writes.isEmpty)
    }

    @Test func noticesWhenAnotherAppTakesOverDuringControl() async throws {
        let session = try await SimulatedSession.inControl()
        let writes = session.mac.writes.count
        session.mac.takeFansElsewhere(rpm: 2000)
        await session.run(for: .seconds(4))
        #expect(session.mac.onlyReturnedFans(after: writes))
        #expect(await session.report.session == nil)
    }

    /// Once macOS has had both fans for two looks in a row, they are anyone's. See `AmbiguousReturnTests`
    /// for an app that takes them sooner.
    @Test func aNewControllerAfterAConfirmedReturnIsLeftAlone() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        #expect(await session.secondsUntilSystem() != nil)
        let writes = session.mac.writes.count
        session.mac.takeFansElsewhere(rpm: 3000)
        await session.run(for: .seconds(30))
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.fansTakenElsewhere == [0, 1])
        #expect(await session.report.authority == .otherController)
        #expect(await session.report.lastRelease?.isConfirmed == true, "that much is certain")
        #expect(session.mac.load() == .none)
        #expect(await session.service.isIdle)
    }

    @Test func refusesToStartWhileTheOldServiceRuns() async {
        let session = SimulatedSession()
        session.mac.setLegacyControllerRunning(true)
        await session.start()
        await #expect(throws: Rejection.self) { try await session.begin(.target(70)) }
    }
}
