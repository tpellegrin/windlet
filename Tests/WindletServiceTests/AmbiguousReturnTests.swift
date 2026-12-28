import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// After a return, a fan looks automatic once and then forced again. The service sees nothing but
/// modes, so it cannot know who did that. It must neither forget a fan that may still be Windlet's nor
/// fight over one that may be somebody else's.
@Suite struct AmbiguousReturnTests {
    enum Failure: CaseIterable, Sendable {
        /// The firmware answers the command with an error. Then nobody but Windlet can have the fan.
        case isRefused
        /// It accepts the command and does nothing. From here that looks as if another app had the fan.
        case isIgnored
    }

    private let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)

    /// Windlet lets go of both fans. One of them does not go back, and the first look at it is wrong.
    private func misreadReturn(
        of fan: Int = 0, _ failure: Failure, mode: FanMode = .automatic
    ) async throws -> SimulatedSession {
        let session = try await SimulatedSession.inControl()
        session.mac.configure {
            if failure == .isRefused { $0.refusesReturnOf = [fan] } else { $0.ignoresReturnOf = [fan] }
            $0.looksAtReturn[fan] = SimulatedMac.Looks([.mode(mode)])
        }
        await session.send(.release(quitting: false))
        try #require(session.mac.falseLooks.map(\.answer) == [.mode(mode)])
        try #require(session.mac.modes[fan] == 1, "it was never returned, whatever the look said")
        return session
    }

    /// The same, long enough ago for the service to have reported it.
    private func contestedFan(_ fan: Int = 0) async throws -> SimulatedSession {
        let session = try await misreadReturn(of: fan, .isIgnored)
        await session.run(for: .seconds(20))
        try #require(await session.report.message.code == "handoff-contested")
        return session
    }

    /// Nobody may forget the fans, start anything or remove the service.
    private func expectOpen(_ session: SimulatedSession, returned: [Int], _ comment: Comment) async {
        let record = OwnershipRecord(
            bootSession: SimulatedMac.bootSession, fans: [FanID(0), FanID(1)], returned: returned.map(FanID.init)
        )
        #expect(session.mac.load() == .record(record), comment)
        #expect(await session.report.authority == .unconfirmed, comment)
        #expect(await session.report.phase == .unconfirmed, comment)
        #expect(await session.report.lastRelease?.isConfirmed == false, comment)
        #expect(await session.report.session == nil, comment)
        #expect(await !session.service.isIdle, comment)
        let begin = ServiceCommand.begin(BeginSession(policy: .target(70), epoch: await session.epoch))
        #expect(await session.send(begin) == .rejected(.handoffPending), comment)
    }

    private func returns(of fan: Int, _ session: SimulatedSession) -> Int {
        session.mac.writes.count { $0.fan == fan && $0.kind == .returnToAutomatic }
    }

    // MARK: - The return fails, and one look says otherwise

    @Test(arguments: Failure.allCases, [0, 1])
    func oneWrongLookDoesNotCloseAFailedReturn(failure: Failure, fan: Int) async throws {
        for mode in [FanMode.automatic, .system] {
            let session = try await misreadReturn(of: fan, failure, mode: mode)
            // Only a return that the firmware accepted can have worked.
            let returned = failure == .isRefused ? [1 - fan] : [0, 1]
            await session.run(for: .seconds(20))
            #expect(session.mac.modes[fan] == 1)
            #expect(session.mac.modes[1 - fan] == 0, "the other one is back")
            await expectOpen(session, returned: returned, "\(mode), 20 s later")
            #expect(returns(of: fan, session) == (failure == .isRefused ? 5 : 1))

            await session.run(for: .seconds(3600))
            await expectOpen(session, returned: returned, "\(mode), an hour later")
            #expect(returns(of: fan, session) == (failure == .isRefused ? 15 : 1), "bounded in any case")
            #expect(returns(of: 1 - fan, session) == 1)
            #expect(await session.takeoverCount == 1)
        }
    }

    /// Nothing but Windlet can have forced this fan, so it goes on without anyone's help.
    @Test(arguments: [0, 1])
    func aRefusedReturnIsNotClosedByOneWrongLook(fan: Int) async throws {
        let session = try await misreadReturn(of: fan, .isRefused)
        await session.run(for: .seconds(20))
        #expect(await session.report.phase == .unconfirmed)
        #expect(session.mac.load() != .none)
        session.mac.configure { $0 = SimulatedMac.Faults() }
        #expect(try #require(await session.secondsUntilSystem()) <= 31)
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.load() == .none)
        #expect(await session.takeoverCount == 1)
    }

    /// Two looks in a row have to find macOS with it. Then everything works as if nothing had been.
    @Test(arguments: [0, 1])
    func aContestedFanIsWatchedUntilItComesBack(fan: Int) async throws {
        let session = try await contestedFan(fan)
        let writes = session.mac.writes.count
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.run(for: .seconds(600))
        #expect(session.mac.writes.count == writes, "a write now could be a fight with another app")
        #expect(await session.report.message.text.hasPrefix("Fan \(fan + 1) had gone back and is out again."))
        // Someone quits the app anyway. That is no confirmation, so the service stays and keeps the note.
        await session.crashApp()
        await session.run(for: .seconds(600))
        #expect(await !session.service.isIdle)
        #expect(session.mac.load() != .none)
        #expect(session.mac.writes.count == writes)
        await session.launchApp()

        session.mac.reclaimFan(fan)
        let seconds = try #require(await session.secondsUntilSystem())
        #expect((0.5...2.6).contains(seconds))
        #expect(session.mac.load() == .none)
        #expect(session.mac.writes.count == writes)
        try await session.begin(.target(70))
    }

    /// The two fans can need different things at the same time.
    @Test(arguments: [0, 1])
    func theOtherFanIsNotAbandoned(contested: Int) async throws {
        let other = 1 - contested
        let session = try await SimulatedSession.inControl()
        session.mac.configure {
            $0.ignoresReturnOf = [contested]
            $0.looksAtReturn[contested] = SimulatedMac.Looks([.mode(.system)])
            $0.refusesReturnOf = [other]
        }
        await session.send(.release(quitting: false))
        await session.run(for: .seconds(60))
        #expect(returns(of: contested, session) == 1)
        #expect(returns(of: other, session) > 5)
        await expectOpen(session, returned: [contested], "both are out")

        session.mac.configure { $0.refusesReturnOf = [] }
        await session.run(for: .seconds(31))
        #expect(session.mac.modes[other] == 0)
        #expect(session.mac.modes[contested] == 1)
        await expectOpen(session, returned: [0, 1], "one fan alone confirms nothing")
        #expect(returns(of: contested, session) == 1)

        session.mac.reclaimFan(contested)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
    }

    // MARK: - Someone asks again

    /// The person at the Mac may decide what Windlet cannot know. Quitting is not such a decision.
    @Test func askingAgainIsWorthOneMoreWrite() async throws {
        let session = try await contestedFan(1)
        await session.send(.release(quitting: false), from: commandLine)
        await session.run(for: .seconds(60))
        #expect(returns(of: 1, session) == 2, "still ignored, and still only one write for one request")
        await expectOpen(session, returned: [0, 1], "asking alone settles nothing")

        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.send(.release(quitting: true))
        await session.run(for: .seconds(60))
        #expect(returns(of: 1, session) == 2)
        #expect(session.mac.modes == [0, 1])

        await session.send(.release(quitting: false))
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(returns(of: 1, session) == 3)
        #expect(returns(of: 0, session) == 1, "this one was back all along")
        #expect(session.mac.load() == .none)
    }

    /// An app repeats a request that was not answered. That must not become the fight it should avoid.
    @Test func askingWithoutEndHasALimit() async throws {
        let session = try await contestedFan()
        for _ in 0..<100 {
            await session.send(.release(quitting: false))
            await session.run(for: .seconds(1))
        }
        #expect(returns(of: 0, session) == 1 + 10)
        await session.run(for: .seconds(5))
        await expectOpen(session, returned: [0, 1], "however often someone asked")
    }

    /// The service has just started and is still looking when the request arrives.
    @Test func aRequestRightAfterARestartCountsAsWell() async throws {
        let session = try await contestedFan()
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.restartService()
        #expect(await session.report.authority == .returning)
        await session.send(.release(quitting: false), from: commandLine)
        #expect(try #require(await session.secondsUntilSystem()) <= 1.5)
        #expect(returns(of: 0, session) == 2)
    }

    // MARK: - What counts as a confirmation

    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// What the looks find, one after the other. Both fans really are back from the start.
        let first: [SimulatedMac.Looks.Answer]
        let second: [SimulatedMac.Looks.Answer]
    }

    private static let truth = SimulatedMac.Looks.Answer.truth
    private static let forced = SimulatedMac.Looks.Answer.mode(.forced)

    /// Both fans have to be with macOS in the same look, and in the next one, too.
    @Test(arguments: [
        Row(testDescription: "one fan at a time", first: [forced, truth, forced, truth], second: [truth, forced, truth, forced]),
        Row(testDescription: "back and forth", first: [truth, forced, truth, forced, truth, forced], second: []),
        Row(testDescription: "a gap", first: [truth, .failure], second: []),
        Row(testDescription: "gaps that alternate", first: [.failure, truth, .failure], second: [truth, .failure, truth]),
        Row(testDescription: "an unknown mode", first: [truth, .mode(.unrecognized(7))], second: []),
        Row(testDescription: "both forced after a good look", first: [truth, forced], second: [truth, forced]),
    ])
    func onlyTwoCompleteLooksInARowConfirm(row: Row) async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure {
            $0.looksAtReturn = [0: SimulatedMac.Looks(row.first), 1: SimulatedMac.Looks(row.second)]
        }
        await session.send(.release(quitting: false))
        #expect(await session.secondsUntilSystem() != nil)
        let expected = (row.first + row.second).filter { $0 != .truth }
        #expect(session.mac.falseLooks.count == expected.count, "every one of them was seen")
        let last = try #require(session.mac.falseLooks.last)
        #expect((session.mac.elapsed - last.at).inSeconds >= 1, "a clean look, half a second, and another one")
        #expect(returns(of: 0, session) <= 5)
        #expect(session.mac.load() == .none)
    }

    /// Resting and turning fans both belong to macOS, and it may change its mind between two looks.
    @Test func restingAndTurningFansAreBothBack() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure {
            $0.looksAtReturn = [0: SimulatedMac.Looks([.mode(.system)]), 1: SimulatedMac.Looks([.truth, .mode(.system)])]
        }
        await session.send(.release(quitting: false))
        #expect((0.5...0.51).contains(try #require(await session.secondsUntilSystem())))
    }

    /// Two wrong looks in a row, and in between the service reads the whole Mac.
    @Test func aCompleteReadingCanContradictTheLooks() async throws {
        let session = try await contestedFan()
        session.mac.configure { $0.looksAtReturn[0] = SimulatedMac.Looks([.mode(.automatic), .mode(.automatic)]) }
        await session.run(for: .seconds(30)) { report in
            #expect(report.authority != .macOS)
            return false
        }
        #expect(session.mac.falseLooks.count == 3)
        await expectOpen(session, returned: [0, 1], "it was out the whole time")
    }

    /// The sensors do not matter for a return, and they must not hold it up either.
    @Test func missingSensorsDoNotPreventTheConfirmation() async throws {
        let session = try await contestedFan()
        let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.map(\.key)
        session.mac.configure { $0.missingSensors = Set(sensors) }
        session.mac.reclaimFan(0)
        await session.run(for: .seconds(3))
        #expect(await session.service.isHandedOver)
        #expect(session.mac.load() == .none)
    }

    // MARK: - Another app

    /// Whether the return was ignored and misread, or worked until another app came: every look is the
    /// same, so everything the service does has to be the same as well.
    @Test func theSameLooksGetTheSameTreatment() async throws {
        let failed = try await SimulatedSession.inControl()
        failed.mac.configure {
            $0.ignoresReturnOf = [0, 1]
            $0.looksAtReturn = [0: SimulatedMac.Looks([.mode(.automatic)]), 1: SimulatedMac.Looks([.mode(.automatic)])]
        }
        await failed.send(.release(quitting: false))
        let taken = try await SimulatedSession.inControl()
        await taken.send(.release(quitting: false))
        #expect(taken.mac.macOSHasFans)
        taken.mac.takeFansElsewhere(rpm: 3000)

        for session in [failed, taken] {
            await session.run(for: .seconds(60))
            await session.restartService()
            await session.run(for: .seconds(60))
            await session.send(.release(quitting: true))
            await session.run(for: .seconds(60))
        }
        #expect(failed.mac.fansTakenElsewhere.isEmpty)
        #expect(taken.mac.fansTakenElsewhere == [0, 1])
        #expect(failed.mac.writes == taken.mac.writes)
        #expect(failed.mac.load() == taken.mac.load())
        #expect(await failed.events.map(\.event) == taken.events.map(\.event))
        #expect(await failed.timeline.map(\.at) == taken.timeline.map(\.at))
        #expect(await failed.timeline.map(\.report.message) == taken.timeline.map(\.report.message))
        #expect(await failed.timeline.map(\.report.authority) == taken.timeline.map(\.report.authority))
    }

    /// The other app takes the fans before the return is confirmed, and insists.
    @Test func anotherAppIsNotFought() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        let writes = session.mac.writes.count
        for _ in 0..<240 {
            session.mac.takeFansElsewhere(rpm: 3000)
            await session.run(for: .milliseconds(250))
        }
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.fansTakenElsewhere == [0, 1])
        await expectOpen(session, returned: [0, 1], "a minute later")
        let events = await session.events.map(\.event)
        #expect(events.last == .handoffUnconfirmed(attempts: 1, contested: [FanID(0), FanID(1)]))
        #expect(!events.contains { if case .handoffConfirmed = $0 { true } else { false } })

        session.mac.fansTakenElsewhere.forEach(session.mac.reclaimFan)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
        #expect(session.mac.writes.count == writes)
        try await session.begin(.target(70))
    }

    // MARK: - Everything that could forget it

    @Test func aRestartOnlyWatchesAContestedFan() async throws {
        let session = try await contestedFan()
        session.mac.configure { $0 = SimulatedMac.Faults() }
        let writes = session.mac.writes.count
        // The new process may or may not know the boot, and may not be able to write.
        for (boot, canWrite) in [
            (SimulatedMac.bootSession, true), (nil, true), ("unknown", true), (SimulatedMac.bootSession, false),
            (SimulatedMac.bootSession, true),
        ] {
            await session.restartService(bootSession: boot, canWrite: canWrite)
            await session.run(for: .seconds(120))
            #expect(session.mac.writes.count == writes, "boot \(boot ?? "nil"), can write: \(canWrite)")
            await expectOpenAfterRestart(session)
        }
        session.mac.reclaimFan(0)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
    }

    private func expectOpenAfterRestart(_ session: SimulatedSession) async {
        #expect(session.mac.load() == .record(OwnershipRecord(
            bootSession: SimulatedMac.bootSession, fans: [FanID(0), FanID(1)], returned: [FanID(0), FanID(1)]
        )))
        #expect(await session.report.authority == .unconfirmed)
        #expect(await session.report.message.code == "handoff-contested")
        #expect(await session.report.lastRelease?.reason.code == ReleaseReason.recoveredAfterRestart.code)
        #expect(await !session.service.isIdle)
        await #expect(throws: Rejection.self) { try await session.begin(.target(70)) }
    }

    /// Windlet's own fan stays Windlet's across a restart.
    @Test func aRestartGoesOnWithARefusedReturn() async throws {
        let session = try await misreadReturn(.isRefused)
        await session.run(for: .seconds(20))
        await session.restartService()
        await session.run(for: .seconds(20))
        await expectOpen(session, returned: [1], "refused again")
        #expect(returns(of: 1, session) == 1, "it was back before the restart")
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.restartService()
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.load() == .none)
    }

    /// After a restart of the Mac the fans start with macOS, and the record means nothing any more.
    @Test func aRestartOfTheMacSettlesIt() async throws {
        let session = try await contestedFan()
        let writes = session.mac.writes.count
        await session.restartService(bootSession: "another boot")
        #expect(session.mac.load() == .none)
        #expect(await session.events.map(\.event).last == .staleRecordIgnored)
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.count == writes)
        #expect(await session.report.authority == .otherController)
    }

    /// The disk is full at the wrong moment. The service itself remembers, but the next one cannot, so
    /// that one treats the fan as Windlet's: a few bounded attempts instead of a forgotten fan.
    @Test func aRecordThatCannotBeUpdatedStaysAsItWas() async throws {
        let session = try await SimulatedSession.inControl()
        let old = session.mac.load()
        session.mac.setStoredOwnership(old, isWritable: false)
        session.mac.configure {
            $0.ignoresReturnOf = [0]
            $0.looksAtReturn[0] = SimulatedMac.Looks([.mode(.automatic)])
        }
        await session.send(.release(quitting: false))
        await session.run(for: .seconds(60))
        #expect(session.mac.load() == old)
        #expect(await session.report.message.code == "handoff-contested")
        #expect(returns(of: 0, session) == 1)
        #expect(await session.events.map(\.event).count { $0 == .recordUpdateFailed } == 1, "said once, tried again")

        await session.restartService()
        await session.run(for: .seconds(3600))
        #expect((6...16).contains(returns(of: 0, session)))
        #expect(session.mac.load() == old)
        #expect(await session.report.authority == .unconfirmed)

        // There is room again.
        session.mac.setStoredOwnership(old)
        session.mac.reclaimFan(0)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
    }

    /// The record is damaged, so the fans may have been any of them. What this process sees counts again.
    @Test func aDamagedRecordIsReplacedByWhatIsKnown() async throws {
        let session = try await contestedFan()
        session.mac.setStoredOwnership(.unreadable)
        session.mac.configure { $0.looksAtReturn[0] = SimulatedMac.Looks([.truth, .mode(.automatic)]) }
        await session.restartService()
        await session.run(for: .seconds(20))
        #expect(returns(of: 0, session) == 2, "one attempt, because nothing said that it had been back")
        #expect(returns(of: 1, session) == 1, "this one did not need any")
        await expectOpen(session, returned: [0], "what this process has seen after its own command")
    }

    /// Something stood in the way and is gone. That is news about the hardware, not about the fan.
    @Test(arguments: [false, true])
    func regainedAccessDoesNotResumeWriting(losesReading: Bool) async throws {
        let session = try await contestedFan()
        let writes = session.mac.writes.count
        session.mac.configure {
            $0.isUnwritable = true
            $0.isUnreachable = losesReading
        }
        // Asking for a session makes the service check its access.
        await #expect(throws: Rejection.self) { try await session.begin(.target(70)) }
        await session.run(for: .seconds(90))
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.run(for: .seconds(300))
        #expect(session.mac.writes.count == writes)
        #expect(session.mac.modes == [1, 0])
        await expectOpen(session, returned: [0, 1], "all access is back")
    }

    // MARK: - The usual case

    /// The note about what came back is made in passing. The return does not take longer for it.
    @Test func anOrdinaryReturnStaysFast() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        #expect(session.mac.load() == .record(OwnershipRecord(
            bootSession: SimulatedMac.bootSession, fans: [FanID(0), FanID(1)], returned: [FanID(0), FanID(1)]
        )), "one look is not enough")
        #expect(await session.report.authority == .returning)
        #expect((0.5...0.51).contains(try #require(await session.secondsUntilSystem())))
        #expect(session.mac.load() == .none)
        guard case .handoffConfirmed(let timing, attempts: 1)? = await session.events.last?.event else {
            Issue.record("expected a return with a single attempt")
            return
        }
        #expect(timing.toAllAutomatic <= .milliseconds(1))
        #expect(timing.toConfirmation <= .seconds(0.51))
    }
}
