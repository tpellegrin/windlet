import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// The look at a fan right before a target fails, although every complete reading is fine. Not sending
/// the target is right then. But a fan in forced mode must not be left without it.
///
/// What the fans were told is read from the simulated Mac, never from what the service says. The app
/// renews its lease all along, so nothing in here ends because of that.
@Suite struct UndeliveredTargetTests {
    private static let failure = HardwareFailure.device(0x86)

    /// Windlet takes over, and the looks before the first targets of one fan go wrong.
    private func takingOver(fan: Int, looks: SimulatedMac.Looks, cpu: Double) async throws -> SimulatedSession {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.configure { $0.looksBeforeTarget[fan] = looks }
        session.mac.setTemperatures(cpu: cpu, gpu: 60)
        try #require(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        try #require(session.mac.falseLooks.map(\.fan) == [fan], "the fault fires in the cycle of the takeover")
        return session
    }

    /// Both fans have responded, and the cycles are back at their ordinary pace. Then it gets hotter,
    /// and the looks before the next targets of one fan go wrong.
    private func steering(fan: Int, looks: SimulatedMac.Looks, cpu: Double = 80) async throws -> SimulatedSession {
        let session = try await SimulatedSession.inControl(cpu: 74)
        await session.run(for: .seconds(60))
        session.mac.configure { $0.looksBeforeTarget[fan] = looks }
        session.mac.setTemperatures(cpu: cpu, gpu: 60)
        let mac = session.mac
        try #require(await session.run(for: .seconds(10)) { _ in !mac.falseLooks.isEmpty })
        try #require(mac.falseLooks.map(\.fan) == [fan])
        return session
    }

    // MARK: - It does not pass

    @Test(arguments: [0, 1], [80.0, 97.0])
    func aFanThatNeverGetsATargetGoesBack(fan: Int, cpu: Double) async throws {
        let session = try await takingOver(fan: fan, looks: SimulatedMac.Looks(then: .failure), cpu: cpu)
        try await expectReturn(of: session, fan: fan, isFirst: true)
        #expect(session.mac.targetWrites(fan: fan).isEmpty)
        #expect(!session.mac.targetWrites(fan: 1 - fan).isEmpty, "the other fan does not have to wait")
        try await expectOnlyANewRequestStartsAgain(session)
    }

    @Test(arguments: [0, 1], [80.0, 97.0])
    func aFanThatMissesLaterTargetsGoesBack(fan: Int, cpu: Double) async throws {
        let session = try await steering(fan: fan, looks: SimulatedMac.Looks(then: .failure), cpu: cpu)
        let targets = session.mac.targetWrites(fan: fan)
        try await expectReturn(of: session, fan: fan, isFirst: false)
        #expect(session.mac.targetWrites(fan: fan) == targets, "it had its old target to the end")
        try await expectOnlyANewRequestStartsAgain(session)
    }

    /// Three looks have to fail over at least one second. So Windlet lets go about one second after the
    /// first, and half a second later both fans have confirmed it. Until then nothing claims success.
    private func expectReturn(of session: SimulatedSession, fan: Int, isFirst: Bool) async throws {
        let mac = session.mac
        let first = try #require(mac.falseLooks.first).at
        #expect(await session.run(for: .seconds(10)) { $0.authority == .macOS })

        let letGo = try #require(mac.writes.first { $0.kind == .returnToAutomatic }).startedAt
        #expect((1...1.05).contains((letGo - first).inSeconds), "\((letGo - first).inSeconds) s")
        #expect((1.5...1.6).contains((mac.elapsed - first).inSeconds), "\((mac.elapsed - first).inSeconds) s")
        #expect(mac.falseLooks.count == 3)
        #expect(await session.releaseReasons == [
            .fan(FanID(fan), .targetNotDelivered(isFirst: isFirst, Self.failure)),
        ])
        #expect(mac.macOSHasFans)
        #expect(mac.load() == .none)
        #expect(await session.report.lastRelease?.isFault == true)
        for index in 0...1 {
            let forced = mac.writes.filter { $0.fan == index && $0.kind == .takeControl }
            #expect(forced.count == 1, "nobody forces a fan again to make a target stick")
        }

        let origin = await session.origin
        let waiting = await session.timeline.filter { $0.at + origin >= first && $0.report.authority == .windlet }
        #expect(waiting.count == 2, "after the first look and after the second")
        for moment in waiting {
            let report = moment.report
            let fans = report.fans
            #expect(fans[fan].check == "pending")
            #expect(fans[fan].requestedRPM != fans[fan].commandedRPM)
            #expect(fans[1 - fan].check != "pending")
            for index in 0...1 {
                #expect(fans[index].commandedRPM == mac.lastTarget(of: index, at: moment.at + origin)?.rounded())
            }
            #expect((fans[fan].commandedRPM == nil) == isFirst)
            #expect(report.areSpeedsReached == false)
            #expect(report.message.text.hasSuffix("Fan \(fan + 1) has not accepted its speed yet."))
        }
        // With the speed still rising, each attempt was about another target.
        if waiting.contains(where: { $0.report.phase != .protecting }) {
            #expect(Set(waiting.map { $0.report.fans[fan].requestedRPM }).count == waiting.count)
        }
    }

    /// The heat stays, the app keeps renewing, and the fan can be reached again.
    private func expectOnlyANewRequestStartsAgain(_ session: SimulatedSession) async throws {
        let writes = session.mac.writes.count
        await session.run(for: .seconds(300))
        session.mac.configure { $0 = SimulatedMac.Faults() }
        await session.run(for: .seconds(300))
        #expect(session.mac.writes.count == writes)
        #expect(await session.report.session == nil)
        #expect(await session.takeoverCount == 1)

        // The ordinary wait takes 20 seconds, and the way up to the speed for 80 °C another 40.
        try await session.begin(.target(70))
        #expect(await session.run(for: .seconds(90)) { $0.areSpeedsReached == true })
    }

    /// Good readings, decisions to hold and failed looks take turns. No three looks in a row fail, and
    /// no new target is due in every other cycle. The wait is over after two seconds all the same.
    @Test(arguments: [0, 1])
    func nothingInBetweenStretchesTheWait(fan: Int) async throws {
        let session = try await steering(fan: fan, looks: SimulatedMac.Looks(then: .failure))
        let mac = session.mac
        let first = try #require(mac.falseLooks.first).at
        var codes: [String] = []
        for missing in [["Tp01"], [], ["Tp01"]] as [Set<String>] {
            mac.configure { $0.missingSensors = missing }
            await session.runToNextCycle()
            codes.append(await session.report.message.code)
        }
        #expect(codes == ["rechecking-telemetry", "regulating-rising", "rechecking-telemetry"])
        #expect(mac.falseLooks.count == 2)
        #expect(await session.report.fans[fan].check == "pending")

        mac.configure { $0.missingSensors = [] }
        #expect(await session.run(for: .seconds(5)) { $0.authority == .returning })
        let letGo = try #require(mac.writes.first { $0.kind == .returnToAutomatic }).startedAt
        #expect((2...2.01).contains((letGo - first).inSeconds), "\((letGo - first).inSeconds) s")
        #expect(mac.falseLooks.count == 2, "the wait was over before the next look")
        #expect(await session.releaseReasons == [
            .fan(FanID(fan), .targetNotDelivered(isFirst: false, Self.failure)),
        ])
        #expect(await session.secondsUntilSystem() != nil)
    }

    /// The next cycle comes five seconds late. Then the wait is over, however good the next look is.
    @Test(arguments: [0, 1], [true, false])
    func aLateCycleSendsNothingAnyMore(fan: Int, isFirst: Bool) async throws {
        let session = isFirst
            ? try await takingOver(fan: fan, looks: SimulatedMac.Looks([.failure]), cpu: 80)
            : try await steering(fan: fan, looks: SimulatedMac.Looks([.failure]))
        let writes = session.mac.writes.count
        session.mac.advance(by: .seconds(5))
        await session.runToNextCycle()
        #expect(session.mac.onlyReturnedFans(after: writes))
        #expect(session.mac.macOSHasFans)
        #expect(await session.releaseReasons == [
            .fan(FanID(fan), .targetNotDelivered(isFirst: isFirst, Self.failure)),
        ])
    }

    /// The same fan cannot be returned either. Then that stays visible, and the other one is back.
    @Test(arguments: [0, 1], [true, false])
    func aFanThatCannotBeReturnedEitherStaysReported(fan: Int, isRefused: Bool) async throws {
        let session = try await steering(fan: fan, looks: SimulatedMac.Looks(then: .failure))
        let mac = session.mac
        mac.configure { if isRefused { $0.refusesReturnOf = [fan] } else { $0.ignoresReturnOf = [fan] } }
        #expect(await session.run(for: .seconds(5)) { $0.authority == .returning })
        let letGo = mac.elapsed
        #expect(mac.modes[1 - fan] == 0, "at once")
        #expect(await session.run(for: .seconds(15)) { $0.authority == .unconfirmed })
        #expect((mac.elapsed - letGo).inSeconds <= 15)
        #expect(mac.load() == .record(OwnershipRecord(
            bootSession: SimulatedMac.bootSession, fans: [FanID(0), FanID(1)], returned: [FanID(1 - fan)]
        )))
        #expect(await session.send(
            .begin(BeginSession(policy: .target(70), epoch: await session.epoch))
        ) == .rejected(.handoffPending))
        await session.run(for: .seconds(600))
        let returned = try #require(mac.writes.firstIndex { $0.kind == .returnToAutomatic })
        #expect(mac.onlyReturnedFans(after: returned))
        #expect(await session.report.authority == .unconfirmed)
    }

    // MARK: - It passes

    /// One or two failed looks cost half a second each. The fan then gets the target of that moment.
    @Test(arguments: [0, 1], [80.0, 97.0])
    func aPassingFailureIsForgiven(fan: Int, cpu: Double) async throws {
        for (misses, isFirst) in [(1, true), (2, true), (1, false), (2, false)] {
            let looks = SimulatedMac.Looks(Array(repeating: .failure, count: misses))
            let session = isFirst
                ? try await takingOver(fan: fan, looks: looks, cpu: cpu)
                : try await steering(fan: fan, looks: looks, cpu: cpu)
            let mac = session.mac
            let first = try #require(mac.falseLooks.first).at
            let targets = mac.targetWrites(fan: fan).count
            #expect(await session.run(for: .seconds(5)) { _ in mac.targetWrites(fan: fan).count > targets })
            let delay = (mac.elapsed - first).inSeconds
            #expect((0.5...0.55).contains(delay / Double(misses)), "\(misses) misses took \(delay) s")
            let late = await session.report.fans[fan]
            #expect(late.commandedRPM == late.requestedRPM)
            #expect(late.commandedRPM == mac.targetWrites(fan: fan).last?.rounded())
            #expect(late.check == "settling", "accepted, and not seen at its speed yet")

            #expect(await session.run(for: .seconds(60)) { $0.areSpeedsReached == true })
            await session.run(for: .seconds(60))
            #expect(mac.falseLooks.count == misses)
            #expect(await session.releaseReasons.isEmpty)
            #expect(mac.writes.filter { $0.kind == .takeControl }.count == 2)
        }
    }

    /// The fan is slow to report forced mode. It gets its target as soon as it does.
    @Test(arguments: [0, 1], [UInt8(0), 3])
    func aFanThatEngagesLateGetsItsTarget(fan: Int, mode: UInt8) async throws {
        let session = SimulatedSession()
        let mac = session.mac
        await session.start()
        try await session.begin(.target(70))
        mac.configure { $0.reportedMode[fan] = mode }
        mac.setTemperatures(cpu: 80, gpu: 60)
        try #require(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        let start = mac.elapsed
        await session.run(for: .seconds(1.2))
        #expect(mac.targetWrites(fan: fan).isEmpty, "the firmware would overwrite it")
        mac.configure { $0.reportedMode = [:] }
        #expect(await session.run(for: .seconds(5)) { _ in !mac.targetWrites(fan: fan).isEmpty })
        #expect((mac.elapsed - start).inSeconds <= 1.6)
        #expect(await session.run(for: .seconds(60)) { $0.areSpeedsReached == true })
        #expect(await session.releaseReasons.isEmpty)
    }

    /// Hot, with a failed look on the way up, and then two minutes at 45 °C.
    @Test(arguments: [0, 1])
    func aForgivenFailureDoesNotKeepTheFansFast(fan: Int) async throws {
        let session = try await steering(fan: fan, looks: SimulatedMac.Looks([.failure]))
        await session.run(for: .seconds(60))
        #expect(session.mac.targets == [5348, 5776])
        session.mac.setTemperatures(cpu: 45, gpu: 40)
        await session.run(for: .seconds(90))
        #expect(session.mac.targets == [1499, 1499])
        #expect(await session.run(for: .seconds(120)) { $0.authority == .macOS })
        #expect(await session.releaseReasons == [.cooledDown])
    }

    // MARK: - An answer that leaves no doubt

    @Test(arguments: [0, 1], [FanMode.automatic, .system, .unrecognized(2)])
    func aDefiniteAnswerEndsItAtOnce(fan: Int, mode: FanMode) async throws {
        let session = try await steering(fan: fan, looks: SimulatedMac.Looks([.mode(mode)]))
        let mac = session.mac
        #expect(mac.macOSHasFans, "in the same cycle")
        let look = try #require(mac.falseLooks.first).at
        #expect(mac.writes.filter { $0.startedAt >= look }.map(\.kind) == [.returnToAutomatic, .returnToAutomatic])
        let fault: FanFault = if case .unrecognized(let value) = mode { .modeUnrecognized(value) } else { .controlReclaimed }
        #expect(await session.releaseReasons == [.fan(FanID(fan), fault)])
        #expect(await session.secondsUntilSystem() != nil)
    }

    @Test(arguments: [0, 1])
    func anUnknownModeEndsTheTakeoverAtOnce(fan: Int) async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.configure { $0.looksBeforeTarget[fan] = SimulatedMac.Looks([.mode(.unrecognized(2))]) }
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease != nil })
        #expect(session.mac.macOSHasFans)
        #expect(session.mac.targetWrites(fan: fan).isEmpty)
        #expect(await session.releaseReasons == [.fan(FanID(fan), .modeUnrecognized(2))])
    }

    // MARK: - Something else ends the session first

    enum End: CaseIterable, Sendable { case stop, quit, timeLimit, lease, userSwitch, battery, sleep }

    /// The session ends between a failed look and the next one, which would have worked.
    @Test(arguments: End.allCases, [0, 1])
    func aSessionThatEndsTakesTheMissingTargetWithIt(end: End, fan: Int) async throws {
        let session = SimulatedSession()
        let mac = session.mac
        await session.start()
        let grant = try await session.begin(.target(70, runsOnBattery: false))
        mac.setTemperatures(cpu: 74, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.phase == .active })
        await session.run(for: .seconds(60))

        // Limits come 0.3 seconds after a cycle, so between that one and its retry.
        await session.runToNextCycle()
        await session.run(for: .seconds(0.3))
        if end == .timeLimit {
            await session.send(.update(session: grant.id, policy: .target(70), timeLimit: .set(60)))
        } else if end == .lease {
            await session.hangApp()
            await session.send(.renew(session: grant.id, sequence: 1000, epoch: await session.epoch))
        }
        if end == .timeLimit || end == .lease { await session.run(for: .seconds(end == .lease ? 9 : 59)) }

        mac.configure { $0.looksBeforeTarget[fan] = SimulatedMac.Looks([.failure]) }
        mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await session.run(for: .seconds(4)) { _ in !mac.falseLooks.isEmpty })
        #expect(await session.report.fans[fan].check == "pending")
        let writes = mac.writes.count
        switch end {
        case .stop, .quit: await session.send(.release(quitting: end == .quit))
        case .userSwitch: mac.setConditions { $0.activeUser = 502 }
        case .battery: mac.setConditions { $0.power = .battery }
        case .sleep: await session.service.prepareForSleep()
        case .timeLimit, .lease: break
        }
        #expect(await session.run(for: .seconds(3)) { $0.authority == .macOS })
        #expect(mac.falseLooks.count == 1)
        #expect(mac.onlyReturnedFans(after: writes), "the missing target is not sent after all")
        let reason: ReleaseReason = switch end {
        case .stop: .requested
        case .quit: .ownerQuit
        case .timeLimit: .timeLimit
        case .lease: .leaseExpired
        case .userSwitch: .userSwitched
        case .battery: .onBattery
        case .sleep: .systemSleep
        }
        #expect(await session.releaseReasons == [reason])
    }

    // MARK: - Recordings

    /// A target that is missing must not make the one of the other fan look like it.
    @Test(arguments: [0, 1])
    func aRecordingKeepsTheTargetsApart(fan: Int) async throws {
        let session = try await takingOver(fan: fan, looks: SimulatedMac.Looks(then: .failure), cpu: 97)
        await session.run(for: .seconds(10))
        let record = await SimulationRecord(scenario: Scenario.all[0], seed: 1, session: session)
        let sample = try #require(record.samples.first { $0.authority == .windlet })
        #expect(sample.commandedRPM[fan] == nil)
        #expect(sample.commandedRPM[1 - fan] == session.mac.targetWrites(fan: 1 - fan).first?.rounded())
        #expect(sample.reason.text.contains("Fan \(fan + 1) has not accepted its speed yet."))
        #expect(record.samples.allSatisfy { $0.authority == .windlet || $0.commandedRPM.isEmpty })
        let texts = record.events.map(\.text)
        #expect(texts.contains("Took over, asking for Fan 1 at 5,348\u{00A0}RPM, Fan 2 at 5,776\u{00A0}RPM"))
        #expect(texts.contains {
            $0.hasSuffix("Fan \(fan + 1) did not get its first speed, because its mode could not be read (SMC result 0x86).")
        })
    }
}
