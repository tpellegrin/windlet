import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// A service died with the fans in its hands. The next one has to return them, or at least must not
/// forget that they are still out, whatever it can and cannot reach.
@Suite struct RecoveryTests {
    private let fans = [FanID(0), FanID(1)]

    /// Windlet really has both fans at the moment the first service dies.
    private func diedInControl() async throws -> SimulatedSession {
        let session = try await SimulatedSession.inControl()
        try #require(session.mac.modes == [1, 1], "the dangerous state: both fans forced")
        try #require(session.mac.load() == .record(OwnershipRecord(bootSession: SimulatedMac.bootSession, fans: fans)))
        return session
    }

    /// The fans may still be out: say so, keep the proof, stay alive and let nobody start.
    private func expectOpenRecovery(_ session: SimulatedSession, _ comment: Comment) async {
        #expect(await session.report.authority == .unconfirmed, comment)
        #expect(await session.report.lastRelease?.isConfirmed == false, comment)
        #expect(await session.report.session == nil, comment)
        #expect(session.mac.load() != .none, comment)
        #expect(await !session.service.isIdle, comment)
        await #expect(throws: Rejection.self, comment) { try await session.begin(.target(70)) }
    }

    // MARK: - Without the usual access

    /// macfan's successor in the same place started as if nothing had happened and took the forced
    /// fans for someone else's.
    @Test func withoutTheRightToWriteTheRecoveryStaysOpen() async throws {
        let session = try await diedInControl()
        let writes = session.mac.writes.count
        await session.restartService(canWrite: false)
        await session.run(for: .seconds(1))
        #expect(await [.returning, .unconfirmed].contains(session.report.authority))
        await session.run(for: .seconds(600))
        await expectOpenRecovery(session, "ten minutes later")
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.modes == [1, 1])

        // macOS gets the fans some other way. This instance can at least see that.
        session.mac.reclaimFan(0)
        session.mac.reclaimFan(1)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
        #expect(await session.service.isIdle)
    }

    @Test func withoutAnyReadingNothingIsConfirmed() async throws {
        let session = try await diedInControl()
        session.mac.configure { $0.isUnreadable = true }
        await session.restartService()
        #expect(session.mac.macOSHasFans, "writing still works, and does not wait for a reading")
        await session.run(for: .seconds(60))
        await expectOpenRecovery(session, "nobody has seen the fans come back")

        session.mac.configure { $0.isUnreadable = false }
        let writes = session.mac.writes.count
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.writes.count == writes, "they had come back long ago")
    }

    @Test func aShortOutageOnlyDelaysTheReturn() async throws {
        let session = try await diedInControl()
        session.mac.configure { $0.isUnreachable = true }
        await session.restartService()
        await session.run(for: .seconds(2))
        #expect(await session.report.authority == .returning)
        #expect(session.mac.modes == [1, 1])
        session.mac.configure { $0.isUnreachable = false }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.load() == .none)
    }

    /// Every attempt was used up while nothing could work. That must not be the last word.
    @Test(arguments: [true, false])
    func theFansComeBackAfterALongOutageToo(isReadable: Bool) async throws {
        let session = try await diedInControl()
        session.mac.configure {
            $0.isUnreachable = !isReadable
            $0.isUnwritable = true
        }
        await session.restartService()
        await session.run(for: .seconds(1800))
        await expectOpenRecovery(session, "half an hour later")
        #expect(session.mac.modes == [1, 1])

        session.mac.configure { $0 = SimulatedMac.Faults() }
        // Write access is checked twice a minute. Readings coming back are noticed in the next cycle.
        #expect(try #require(await session.secondsUntilSystem()) <= (isReadable ? 34 : 3))
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.load() == .none)
        #expect(await session.takeoverCount == 1, "nothing starts again by itself")
    }

    @Test func attemptsAreBoundedWhileNothingChanges() async throws {
        let session = try await diedInControl()
        session.mac.configure { $0.ignoresReturnOf = [0, 1] }
        await session.restartService()
        await session.run(for: .seconds(1800))
        let writes = session.mac.writes.count
        await session.run(for: .seconds(1800))
        #expect(session.mac.writes.count == writes)
        await expectOpenRecovery(session, "an hour later")
    }

    // MARK: - What the record proves

    @Test func aDamagedRecordStillMeansBothFans() async throws {
        let session = try await diedInControl()
        session.mac.setStoredOwnership(.unreadable)
        await session.restartService()
        #expect(session.mac.macOSHasFans)
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.load() == .none)
    }

    @Test func fansThatAreBackAlreadyAreOnlyLookedAt() async throws {
        let session = try await diedInControl()
        session.mac.reclaimFan(0)
        session.mac.reclaimFan(1)
        let writes = session.mac.writes.count
        await session.restartService()
        #expect(session.mac.load() != .none, "one look proves nothing yet")
        #expect(await session.report.authority == .returning)
        let seconds = try #require(await session.secondsUntilSystem())
        #expect((0.5...1).contains(seconds))
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.load() == .none)
    }

    @Test func onlyTheFanThatIsStillOutIsWrittenTo() async throws {
        let session = try await diedInControl()
        session.mac.reclaimFan(0)
        let writes = session.mac.writes.count
        await session.restartService()
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.writes.dropFirst(writes).map(\.fan) == [1])
    }

    struct Boots: Sendable {
        let recorded: String?
        let current: String?
        let provesARestart: Bool
    }

    /// Only two known boots that differ prove that the Mac was restarted in between.
    @Test(arguments: [
        Boots(recorded: "boot-1", current: "boot-2", provesARestart: true),
        Boots(recorded: "boot-1", current: "boot-1", provesARestart: false),
        Boots(recorded: "boot-1", current: nil, provesARestart: false),
        Boots(recorded: nil, current: "boot-2", provesARestart: false),
        Boots(recorded: nil, current: nil, provesARestart: false),
        // Earlier versions wrote the word instead of nothing.
        Boots(recorded: "unknown", current: "boot-2", provesARestart: false),
        Boots(recorded: "boot-1", current: "unknown", provesARestart: false),
        Boots(recorded: "unknown", current: "unknown", provesARestart: false),
        Boots(recorded: "", current: "boot-2", provesARestart: false),
    ])
    func anUnknownBootProvesNothing(boots: Boots) async throws {
        let session = try await diedInControl()
        session.mac.setStoredOwnership(.record(OwnershipRecord(bootSession: boots.recorded, fans: fans)))
        let writes = session.mac.writes.count
        await session.restartService(bootSession: boots.current)
        await session.run(for: .seconds(10))
        #expect(session.mac.load() == .none)
        if boots.provesARestart {
            // Fans start in automatic mode after a restart. Whoever has them now is not Windlet.
            #expect(session.mac.writes.count == writes)
            #expect(session.mac.modes == [1, 1])
            #expect(await session.report.authority == .otherController)
            #expect(await session.report.lastRelease == nil, "nothing of Windlet's was returned")
        } else {
            #expect(session.mac.onlyReturnedFans(after: writes))
            #expect(session.mac.macOSHasFans)
            #expect(await session.report.authority == .macOS)
        }
    }

    // MARK: - Confirming

    /// Two complete looks in a row, half a second apart. Anything in between starts the count again.
    @Test func aMissedLookBreaksTheConfirmation() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        #expect(session.mac.macOSHasFans, "the first look has found both fans in automatic mode")
        session.mac.configure { $0.isUnreadable = true }
        await session.run(for: .seconds(0.6))
        session.mac.configure { $0.isUnreadable = false }
        #expect(await session.report.authority == .returning)
        let start = session.mac.elapsed
        var looks: [Duration] = []
        #expect(await session.run(for: .seconds(10)) { $0.authority == .macOS })
        looks = await session.timeline.map(\.at)
        #expect((session.mac.elapsed - start).inSeconds >= 0.5, "\(looks.suffix(4))")
        let last = try #require(await session.events.last)
        guard case .handoffConfirmed(let timing, attempts: 1) = last.event else {
            Issue.record("expected a confirmed return with a single attempt, got \(last.event)")
            return
        }
        #expect(timing.toConfirmation - timing.toAllAutomatic >= .seconds(0.5))
    }

    /// The last command of the dead process can take effect after the first look at the fans.
    @Test func aLateEffectOfTheOldInstanceIsUndone() async throws {
        let session = try await diedInControl()
        session.mac.reclaimFan(0)
        session.mac.reclaimFan(1)
        await session.restartService()
        #expect(await session.report.authority == .returning)
        session.mac.takeFansElsewhere(rpm: 3000) // What the hardware would show.
        #expect(try #require(await session.secondsUntilSystem()) <= 2)
        #expect(session.mac.macOSHasFans)
    }

    /// The new instance returned both fans, saw them back once, and then somebody else took them. It
    /// cannot know that. It must not compete, and must not forget the fans either.
    @Test func aFanTakenBeforeItsReturnIsConfirmedStaysOpen() async throws {
        let session = try await diedInControl()
        await session.restartService()
        #expect(session.mac.macOSHasFans)
        let writes = session.mac.writes.count
        session.mac.takeFansElsewhere(rpm: 3000)
        await session.run(for: .seconds(600))
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.fansTakenElsewhere == [0, 1])
        await expectOpenRecovery(session, "nobody can say whose they are")
        #expect(await session.report.transitions.last?.kind == .returnFailed)

        // The other app lets go of them.
        session.mac.fansTakenElsewhere.forEach(session.mac.reclaimFan)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
        #expect(session.mac.writes.count == writes)
    }

    @Test func theOldSessionStaysOver() async throws {
        let session = SimulatedSession()
        await session.start()
        let grant = try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
        let oldEpoch = await session.epoch
        await session.restartService()
        for epoch in [oldEpoch, await session.epoch] {
            let renewal = ServiceCommand.renew(session: grant.id, sequence: 1000, epoch: epoch)
            #expect(await session.send(renewal) == .rejected(.unknownSession))
        }
        await session.run(for: .seconds(120))
        #expect(await session.takeoverCount == 1, "however hot it stays")
        #expect(session.mac.macOSHasFans)
    }
}
