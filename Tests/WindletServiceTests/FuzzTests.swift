import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Random work, faults and interruptions, with the promises checked after every control cycle.
///
/// Runs a few seeds by default. For a longer soak: `WINDLET_SEEDS=500 ./Scripts/swift-test.sh --filter Fuzz`.
@Suite struct FuzzTests {
    private static var seeds: ClosedRange<UInt64> {
        let count = ProcessInfo.processInfo.environment["WINDLET_SEEDS"].flatMap(UInt64.init) ?? 32
        return 1...max(count, 1)
    }

    @Test func promisesHoldUnderRandomTrouble() async {
        await Self.runSeeds(Self.scenario, expecting: [
            "took-over", "protecting", "confirmed", "unconfirmed", "cooled-down", "on-battery", "system-sleep", "requested",
            "owner-disconnected", "lease-expired", "user-switched", "telemetry", "fan-fault", "control-reclaimed", "recovered-after-restart",
            "time-limit", "restart-without-writer", "answer-too-late", "answer-in-time", "hung-across-sleep",
            "look-failed", "return-misread", "delivered-too-late",
        ])
    }

    @Test func promisesHoldWhenFailuresMeet() async {
        await Self.runSeeds(Self.badDay, expecting: [
            "first-target-missed", "later-target-missed", "target-after-a-miss", "return-after-a-miss", "hot",
            "return-refused", "return-ignored", "return-misread", "restart-while-open", "refused-while-open", "left-alone",
            "asked-again", "retried", "came-back-by-itself",
            "other-app-between-looks", "other-app-after-return", "old-command", "repeated-command",
        ] + SettlingEvent.allCases.map { "\($0)" })
    }

    /// Runs a scenario with every seed. Trouble that never happened proves nothing, so this also checks
    /// that all of it did.
    private static func runSeeds(
        _ scenario: @escaping @Sendable (UInt64) async -> [String], expecting expected: [String]
    ) async {
        var seen: [String: Int] = [:]
        await withTaskGroup(of: [String].self) { group in
            for seed in seeds { group.addTask { await scenario(seed) } }
            for await codes in group { for code in codes { seen[code, default: 0] += 1 } }
        }
        for code in expected { #expect(seen[code, default: 0] > 0, "never saw \(code)") }
        print("Fuzz coverage:", seen.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }

    /// What people asked for and what happened to the service, kept apart from what the service says.
    private struct Notes {
        /// Sessions that somebody was granted, with the moment each one has to be over.
        var grants: [(at: Duration, end: Duration?)] = []
        /// How many events there were when the service was replaced by a new instance.
        var restarts: [Int] = []
        var hasWriter = true
        var codes: [String] = []
    }

    /// Returns a code for everything that happened.
    @Sendable private static func scenario(seed: UInt64) async -> [String] {
        var random = SeededGenerator(seed: seed &* 7919)
        let session = SimulatedSession(seed: seed)
        let mac = session.mac
        var notes = Notes()
        await session.start()

        for _ in 0..<40 {
            // Usually things are fine first, so that there is something at stake.
            if Int.random(in: 0..<5, using: &random) > 0 { await settle(session, &notes, using: &random) }
            await run(session, for: Double.random(in: 5...90, using: &random), seed: seed)
            await disturb(session, &notes, seed: seed, using: &random)
            await run(session, for: Double.random(in: 1...40, using: &random), seed: seed)
        }
        await checkThatNothingStartedByItself(session, notes, seed: seed)

        // Whatever happened, once the hardware works again the fans can always be returned.
        mac.configure { $0 = SimulatedMac.Faults() }
        if !notes.hasWriter { await session.restartService() }
        mac.setConditions { $0.activeUser = SimulatedMac.user }
        await session.send(.release(quitting: false))
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS }, "seed \(seed)")
        #expect(mac.macOSHasFans, "seed \(seed)")
        #expect(mac.load() == .none, "seed \(seed)")

        return await notes.codes + session.events.compactMap {
            switch $0.event {
            case .tookOver: "took-over"
            case .protecting: "protecting"
            case .handoffConfirmed: "confirmed"
            case .handoffUnconfirmed: "unconfirmed"
            case .releasing(let reason): reason.code
            case .sessionBegan, .sessionEnded, .staleRecordIgnored, .recordClearFailed, .recordUpdateFailed: nil
            }
        }
    }

    private static func run(_ session: SimulatedSession, for seconds: Double, seed: UInt64) async {
        let mac = session.mac
        let context = "seed \(seed) at \(await session.elapsed.inSeconds) s"
        await session.run(for: .seconds(seconds)) { report in
            let own = mac.modes.indices.filter { mac.modes[$0] == 1 && !mac.fansTakenElsewhere.contains($0) }
            // Between two cycles a fan can get stuck, and another app can take it. The report says how old it is.
            let isFresh = report.ageInSeconds.map { $0 < 0.01 } ?? false
            if report.authority == .macOS {
                #expect(isFresh ? mac.macOSHasFans : own.isEmpty, "claimed macOS without it being true, \(context)")
            }
            if !own.isEmpty {
                #expect(mac.load() != .none, "forced fans without an ownership record, \(context)")
                #expect(report.authority != .macOS && report.authority != .otherController, "\(context)")
            }
            if report.authority == .windlet {
                #expect(report.areSpeedsReached != true || !own.contains { isWaiting($0, mac) }, "a target is missing, \(context)")
                for fan in report.fans {
                    let sent = mac.lastTarget(of: fan.index, at: mac.elapsed)
                    #expect(fan.commandedRPM == sent?.rounded(), "\(fan.name) was never told that, \(context)")
                    guard isFresh, report.areSpeedsReached == true else { continue }
                    let isThere = sent.map { abs(mac.speeds[fan.index] - $0) <= max(200, $0 / 10) + 10 } ?? false
                    #expect(isThere, "\(fan.name) is not at its speed, \(context)")
                }
            }
            if report.session == nil {
                #expect(report.phase != .active && report.phase != .protecting && report.phase != .waiting, "\(context)")
            }
            return false
        }
    }

    private static func isRejected(_ reply: ServiceReply) -> Bool {
        if case .rejected = reply { true } else { false }
    }

    /// Whether the last thing that happened to a fan is that a target could not be sent.
    private static func isWaiting(_ fan: Int, _ mac: SimulatedMac) -> Bool {
        let look = mac.falseLooks.last { $0.fan == fan && $0.isBeforeTarget && $0.answer == .failure }
        guard let look, let write = mac.writes.last(where: { $0.fan == fan }) else { return false }
        return write.at <= look.at
    }

    /// Every takeover belongs to a session, every session to somebody's wish, and no fan is taken or
    /// steered once the time is up.
    private static func checkThatNothingStartedByItself(_ session: SimulatedSession, _ notes: Notes, seed: UInt64) async {
        var begun = 0
        var isArmed = false
        for (index, entry) in await session.events.enumerated() {
            if notes.restarts.contains(index) { isArmed = false }
            switch entry.event {
            case .sessionBegan: (begun, isArmed) = (begun + 1, true)
            case .sessionEnded, .handoffUnconfirmed: isArmed = false
            // These are the only ones after which Adaptive goes on by itself.
            case .releasing(.cooledDown), .releasing(.onBattery), .releasing(.systemSleep): break
            case .releasing: isArmed = false
            case .tookOver: #expect(isArmed, "took over without a session, seed \(seed) at \(entry.at.inSeconds) s")
            default: break
            }
        }
        #expect(begun == notes.grants.count, "seed \(seed)")

        for (index, grant) in notes.grants.enumerated() {
            guard let end = grant.end else { continue }
            let next = notes.grants.dropFirst(index + 1).first?.at ?? session.mac.elapsed
            let late = session.mac.writes.filter {
                $0.kind != .returnToAutomatic && $0.startedAt >= end && $0.startedAt < next
            }
            #expect(late.isEmpty, "seed \(seed): \(late) after the end at \(end)")
        }
    }

    /// A fan in forced mode has a target or goes back, however many looks at it fail. Read from the list
    /// of everything that was written, with no word from the service.
    private static func checkThatNoFanWaits(_ mac: SimulatedMac, _ codes: inout [String], seed: UInt64) {
        // Two seconds, and the few calls until the first write of the return.
        let limit = Duration.seconds(2.05)
        for fan in 0...1 {
            let writes = mac.writes.filter { $0.fan == fan }
            for (index, write) in writes.enumerated() where write.kind == .takeControl {
                let next = index + 1 < writes.count ? writes[index + 1] : nil
                #expect(next.map { $0.startedAt - write.at <= limit } ?? false, "seed \(seed): \(write), then \(String(describing: next))")
            }
            for look in mac.falseLooks where look.fan == fan && look.isBeforeTarget && look.answer == .failure {
                let next = writes.first { $0.startedAt >= look.at }
                #expect(next.map { $0.startedAt - look.at <= limit } ?? false, "seed \(seed): \(look), then \(String(describing: next))")
                let isFirst = writes.last { $0.at <= look.at }?.kind == .takeControl
                codes.append(isFirst ? "first-target-missed" : "later-target-missed")
                codes.append(next?.kind == .returnToAutomatic ? "return-after-a-miss" : "target-after-a-miss")
            }
        }
    }

    // MARK: - Several failures at once

    /// Faults that can hide behind each other. Every round begins with a new wish and ends with both fans
    /// back. In between, the looks before the targets of one fan fail while the Mac gets hot, the way back
    /// fails as well and a look says otherwise or another app helps itself, and old commands arrive.
    @Sendable private static func badDay(seed: UInt64) async -> [String] {
        var random = SeededGenerator(seed: seed &* 104_729)
        let session = SimulatedSession(seed: seed)
        let mac = session.mac
        let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)
        var codes: [String] = []
        /// Commands that something else has overtaken. None of them may ever count again.
        var overtaken: [AdaptiveRequest] = []
        /// Since when nobody has wanted Adaptive any more, and when somebody did again.
        var quiet: [(from: Duration, to: Duration)] = []
        await session.start()

        func deliverOldCommand() async {
            guard let old = overtaken.randomElement(using: &random) else { return }
            let writes = mac.writes.count
            let before = await session.report.session
            let reply = await session.send(.requestAdaptive(old), from: commandLine)
            let answer = await session.send(.answerRequest(id: old.id, isAccepted: true))
            #expect(isRejected(reply) && isRejected(answer), "seed \(seed): an old command counted")
            #expect(await session.report.session?.configuredTarget == before?.configuredTarget, "seed \(seed)")
            #expect(mac.writes.count == writes, "seed \(seed)")
        }

        for round in 0..<6 {
            let context = "seed \(seed), round \(round), \(await session.elapsed.inSeconds) s"
            let (looks, earlierWrites) = (mac.falseLooks.count, mac.writes.count)
            let fan = Int.random(in: 0...1, using: &random)
            let target = Double(Int.random(in: 62...74, using: &random))
            mac.setTemperatures(cpu: target + Double.random(in: 4...9, using: &random), gpu: 50)
            let command = mac.request(.target(target))
            if let end = quiet.indices.last { quiet[end].to = mac.elapsed }
            #expect(await session.send(.requestAdaptive(command), from: commandLine) == .requestQueued(id: command.id), "\(context)")
            guard case .began(let grant, _) = await session.send(.answerRequest(id: command.id, isAccepted: true)) else {
                Issue.record("a new command has to count, \(context)")
                return codes
            }
            await session.keep(grant)
            if !overtaken.isEmpty { codes.append("repeated-command") }
            await deliverOldCommand()

            // Everything that will go wrong is in place before the first of it happens.
            let isLater = Bool.random(using: &random)
            if isLater {
                await session.run(for: .seconds(60)) { $0.areSpeedsReached == true }
                await run(session, for: Double.random(in: 0...30, using: &random), seed: seed)
            }
            let misses = (0..<Int.random(in: 0...4, using: &random)).map { _ in
                Bool.random(using: &random) ? SimulatedMac.Looks.Answer.failure : .truth
            }
            let afterwards = Bool.random(using: &random) ? SimulatedMac.Looks.Answer.failure : .truth
            let stuck = Int.random(in: 0...1, using: &random)
            let isRefused = Bool.random(using: &random)
            let isStuck = Int.random(in: 0..<3, using: &random) > 0
            let claims: [SimulatedMac.Looks.Answer] = [
                [], [.mode(.automatic)], [.mode(.system)], [.failure, .mode(.automatic)], [.truth, .mode(.system)],
            ].randomElement(using: &random)!
            mac.configure {
                $0.looksBeforeTarget[fan] = SimulatedMac.Looks(misses, then: afterwards)
                guard isStuck else { return }
                if isRefused { $0.refusesReturnOf = [stuck] } else { $0.ignoresReturnOf = [stuck] }
                $0.looksAtReturn[stuck] = SimulatedMac.Looks(claims)
            }
            if !isLater { await session.run(for: .seconds(60)) { $0.authority == .windlet } }
            let late = mac.request(.target(60))
            let hot = Double.random(in: 80...99, using: &random)
            mac.setTemperatures(cpu: hot, gpu: 60)
            if hot >= 95 { codes.append("hot") }
            await run(session, for: Double.random(in: 0...7, using: &random), seed: seed)

            let event = SettlingEvent.allCases.randomElement(using: &random)!
            let restartedAt = event == .restartOfTheService ? mac.elapsed : .zero
            await session.happen(event)
            codes.append("\(event)")
            overtaken += [command, late]
            #expect(await session.send(.requestAdaptive(late), from: commandLine) == .rejected(.superseded), "\(event), \(context)")
            codes.append("old-command")
            // Sleep only interrupts a session. All the others end it.
            if event == .wake { await session.send(.release(quitting: Bool.random(using: &random))) }
            quiet.append((mac.elapsed, .seconds(Int64.max)))
            #expect(await session.report.session == nil, "\(event), \(context)")

            if mac.modes.contains(1) {
                codes.append(isRefused ? "return-refused" : "return-ignored")
                let claims = mac.falseLooks.dropFirst(looks).filter { !$0.isBeforeTarget && $0.answer != .failure }
                if !claims.isEmpty { codes.append("return-misread") }
                // Did the process that had sent the return see the fan back after it?
                let returns = mac.writes.dropFirst(earlierWrites).filter { $0.fan == stuck && $0.kind == .returnToAutomatic }
                let wasSeenBack = claims.contains { claim in
                    returns.contains { $0.at <= claim.at && ($0.at >= restartedAt || claim.at < restartedAt) }
                }
                if Bool.random(using: &random) {
                    await session.restartService()
                    codes.append("restart-while-open")
                }
                if !isRefused, wasSeenBack {
                    // By now it could be anybody's. What was asked for last may still take a moment.
                    await run(session, for: 1, seed: seed)
                    let writes = mac.writes.count
                    await run(session, for: Double.random(in: 1...90, using: &random), seed: seed)
                    #expect(mac.writes.count == writes, "wrote to a fan that may be somebody else's, \(context)")
                    codes.append("left-alone")
                }
            } else if !isStuck, Bool.random(using: &random) {
                // Another app takes the fans while Windlet still wants to look at them, or later.
                let isBetweenLooks = await session.report.authority == .returning
                if !isBetweenLooks { await run(session, for: 5, seed: seed) }
                codes.append(isBetweenLooks ? "other-app-between-looks" : "other-app-after-return")
                mac.takeFansElsewhere(rpm: 3000)
                let writes = mac.writes.count
                await run(session, for: Double.random(in: 1...90, using: &random), seed: seed)
                await deliverOldCommand()
                #expect(mac.writes.count == writes, "competed with another app, \(context)")
                #expect(mac.targets == [3000, 3000], "\(context)")
                mac.reclaimFan(0)
                mac.reclaimFan(1)
            }
            await run(session, for: Double.random(in: 0...60, using: &random), seed: seed)
            await deliverOldCommand()
            if mac.modes.contains(1) {
                // Not even a new wish counts as long as nobody knows who has that fan. Right after a restart
                // there may be more than one reason for that.
                let begin = ServiceCommand.begin(BeginSession(policy: .target(target), epoch: await session.epoch))
                #expect(isRejected(await session.send(begin)), "\(context)")
                #expect(await session.report.session == nil, "\(context)")
                codes.append("refused-while-open")
            }

            // The hardware works again. A person asks for the fans once more, or the fan gives in by itself.
            // Without either, a return that was refused still has to go on.
            mac.configure { $0 = SimulatedMac.Faults() }
            var patience = Duration.seconds(5)
            if mac.modes.contains(1) {
                if Bool.random(using: &random) {
                    await session.send(.release(quitting: false))
                    codes.append("asked-again")
                } else if isRefused {
                    patience = .seconds(31)
                    codes.append("retried")
                } else {
                    mac.reclaimFan(stuck)
                    codes.append("came-back-by-itself")
                }
            }
            #expect(await session.run(for: patience) { $0.authority == .macOS }, "\(context)")
            #expect(mac.macOSHasFans && mac.load() == .none, "\(context)")
            for fan in 0...1 {
                let takeovers = mac.writes.dropFirst(earlierWrites).count { $0.fan == fan && $0.kind == .takeControl }
                #expect(takeovers <= 1, "took fan \(fan) again without a new wish, \(context)")
            }
        }

        checkThatNoFanWaits(mac, &codes, seed: seed)
        for pause in quiet {
            let forced = mac.writes.filter { $0.kind != .returnToAutomatic && $0.startedAt >= pause.from && $0.startedAt < pause.to }
            #expect(forced.isEmpty, "seed \(seed): \(forced) although nobody wanted it")
        }
        return codes
    }

    /// Working hardware, someone at the screen, and a session on a random load.
    private static func settle(
        _ session: SimulatedSession, _ notes: inout Notes, using random: inout SeededGenerator
    ) async {
        let mac = session.mac
        mac.configure { $0 = SimulatedMac.Faults() }
        if !notes.hasWriter { await restart(session, &notes, canWrite: true, bootSession: SimulatedMac.bootSession) }
        mac.setConditions { $0 = HostConditions(power: .adapter, pressure: .nominal, activeUser: SimulatedMac.user) }
        let isBusy = Int.random(in: 0..<4, using: &random) > 0
        let cpu = Double.random(in: isBusy ? 10...60 : 1...4, using: &random)
        let gpu = Double.random(in: isBusy ? 10...60 : 1...2, using: &random)
        mac.setLoad(cpuWatts: cpu, gpuWatts: gpu, burstWatts: isBusy ? 12 : 0)
        let policy = AdaptivePolicy.target(
            Double(Int.random(in: 60...85, using: &random)),
            style: ResponseStyle.allCases.randomElement(using: &random)!,
            runsOnBattery: Bool.random(using: &random)
        )
        let timeLimit = Int.random(in: 0..<3, using: &random) == 0 ? Double.random(in: 60...200, using: &random) : nil
        let start = mac.elapsed
        guard (try? await session.begin(policy, timeLimit: timeLimit)) != nil else { return }
        notes.grants.append((start, timeLimit.map { start + .seconds($0) }))
    }

    private static func restart(
        _ session: SimulatedSession, _ notes: inout Notes, canWrite: Bool, bootSession: String?
    ) async {
        notes.restarts.append(await session.events.count)
        notes.hasWriter = canWrite
        await session.restartService(bootSession: bootSession, canWrite: canWrite)
    }

    /// Someone types `windlet adaptive`. By the time the service hears of it, or the app says yes, the
    /// request may be void.
    private static func askFromCommandLine(
        _ session: SimulatedSession, _ notes: inout Notes, seed: UInt64, using random: inout SeededGenerator
    ) async {
        let request = session.mac.request(.target(Double(Int.random(in: 60...85, using: &random))))
        let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)
        if Int.random(in: 0..<3, using: &random) == 0 {
            await session.send(.release(quitting: Bool.random(using: &random)))
            guard session.mac.conditions().activeUser == SimulatedMac.user else { return }
            #expect(await session.send(.requestAdaptive(request), from: commandLine) == .rejected(.superseded), "seed \(seed)")
            notes.codes.append("delivered-too-late")
            return
        }
        guard case .requestQueued = await session.send(.requestAdaptive(request), from: commandLine) else { return }
        let isVoid = Bool.random(using: &random)
        if isVoid {
            if Bool.random(using: &random) {
                await session.send(.release(quitting: false))
            } else {
                await run(session, for: 11, seed: seed)
            }
        }
        let start = session.mac.elapsed
        let hadSession = await session.report.session != nil
        let reply = await session.send(.answerRequest(id: request.id, isAccepted: true))
        if isVoid {
            #expect(reply == .rejected(.requestClosed), "seed \(seed)")
            notes.codes.append("answer-too-late")
        } else if case .began(let grant, _) = reply {
            await session.keep(grant)
            notes.grants.append((start, nil))
            notes.codes.append("answer-in-time")
        } else if hadSession, case .status = reply {
            // The request had no time limit, so the session has none any more.
            notes.grants[notes.grants.count - 1].end = nil
            notes.codes.append("answer-in-time")
        }
    }

    private static func disturb(
        _ session: SimulatedSession, _ notes: inout Notes, seed: UInt64, using random: inout SeededGenerator
    ) async {
        let mac = session.mac
        let fan = Int.random(in: 0...1, using: &random)
        switch Int.random(in: 0..<19, using: &random) {
        case 0:
            let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.map(\.key)
            let missing = Set(sensors.shuffled(using: &random).prefix(Int.random(in: 1...14, using: &random)))
            mac.configure { $0.missingSensors = missing }
        case 1, 2:
            let kind = Int.random(in: 0..<5, using: &random)
            let isMisread = kind < 2 && Bool.random(using: &random)
            mac.configure {
                if isMisread { $0.looksAtReturn[fan] = SimulatedMac.Looks([.mode(.automatic)]) }
                switch kind {
                case 0: $0.refusesReturnOf = [fan]
                case 1: $0.ignoresReturnOf = [fan]
                case 2: $0.refusesControlOf = [fan]
                case 3: $0.ignoresControlOf = [fan]
                default: $0.refusesTargetOf = [fan]
                }
            }
            // A failing return only matters when there is something to return.
            if kind < 2 { await session.send(.release(quitting: Bool.random(using: &random))) }
            if isMisread, mac.modes[fan] == 1 { notes.codes.append("return-misread") }
        case 3:
            let speed = Double.random(in: 0...2000, using: &random)
            let isStuck = Bool.random(using: &random)
            mac.configure { if isStuck { $0.stuckSpeed = [fan: speed] } else { $0.discardsTargetOf = [fan] } }
        case 4:
            let latency = Double.random(in: 0...0.2, using: &random)
            let broken = Int.random(in: 0..<4, using: &random)
            mac.configure {
                $0.latency = .seconds(latency)
                $0.isUnreachable = broken == 1
                $0.isUnreadable = broken == 2
                $0.isUnwritable = broken == 3
            }
        case 5:
            mac.reclaimFan(fan)
        case 6:
            mac.setConditions { $0.power = .battery }
        case 7:
            let pressure = ThermalPressure.allCases.randomElement(using: &random)!
            mac.setConditions { $0.pressure = pressure }
        case 8:
            mac.setConditions { $0.activeUser = fan == 0 ? nil : 502 }
        case 9:
            await session.crashApp()
            await session.launchApp()
        case 10:
            await restart(session, &notes, canWrite: true, bootSession: SimulatedMac.bootSession)
        case 11:
            await session.send(.release(quitting: false))
        case 12:
            await session.hangApp()
            await run(session, for: 12, seed: seed)
            await session.crashApp()
            await session.launchApp()
        case 13:
            // The new instance may not know the boot, and may not be able to change anything.
            let boot = [nil, "unknown", SimulatedMac.bootSession].randomElement(using: &random)!
            let wasHeld = mac.modes.contains(1)
            let canWrite = Bool.random(using: &random)
            await restart(session, &notes, canWrite: canWrite, bootSession: boot)
            if wasHeld, !canWrite { notes.codes.append("restart-without-writer") }
        case 14:
            await askFromCommandLine(session, &notes, seed: seed, using: &random)
        case 15:
            // The app hangs, the Mac sleeps and wakes up. However hot it is, nobody may take the fans.
            await session.hangApp()
            await session.sleep(for: .seconds(Double.random(in: 1...20_000, using: &random)))
            mac.setTemperatures(cpu: 97, gpu: 90)
            let count = await session.takeoverCount
            await run(session, for: 12, seed: seed)
            #expect(await session.takeoverCount == count, "seed \(seed)")
            notes.codes.append("hung-across-sleep")
            await session.crashApp()
            await session.launchApp()
        case 16:
            // It gets hot, and the looks before the next targets of one fan fail.
            let count = mac.falseLooks.count
            mac.configure { $0.looksBeforeTarget[fan] = SimulatedMac.Looks(then: .failure) }
            mac.setTemperatures(cpu: 97, gpu: 60)
            await run(session, for: 5, seed: seed)
            if mac.falseLooks.count > count { notes.codes.append("look-failed") }
        case 17:
            // The work is done, for long enough that the fans go back as they should.
            mac.setTemperatures(cpu: 45, gpu: 40)
            await run(session, for: 200, seed: seed)
        default:
            await session.sleep(for: .seconds(Double.random(in: 1...20_000, using: &random)))
        }
    }
}
