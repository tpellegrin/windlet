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
        var seen: [String: Int] = [:]
        await withTaskGroup(of: [String].self) { group in
            for seed in Self.seeds { group.addTask { await Self.scenario(seed: seed) } }
            for await codes in group { for code in codes { seen[code, default: 0] += 1 } }
        }
        // Trouble that never happened proves nothing, so check that all of it did.
        let expected = [
            "took-over", "protecting", "confirmed", "unconfirmed", "cooled-down", "on-battery", "system-sleep", "requested",
            "owner-disconnected", "lease-expired", "user-switched", "telemetry", "fan-fault", "control-reclaimed", "recovered-after-restart",
            "time-limit", "restart-without-writer", "answer-too-late", "answer-in-time", "hung-across-sleep",
        ]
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
    private static func scenario(seed: UInt64) async -> [String] {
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
            case .fansTakenAfterReturn: "taken-after-return"
            case .handoffUnconfirmed: "unconfirmed"
            case .releasing(let reason): reason.code
            case .sessionBegan, .sessionEnded, .staleRecordIgnored, .recordClearFailed: nil
            }
        }
    }

    private static func run(_ session: SimulatedSession, for seconds: Double, seed: UInt64) async {
        let mac = session.mac
        let context = "seed \(seed) at \(await session.elapsed.inSeconds) s"
        await session.run(for: .seconds(seconds)) { report in
            if report.authority == .macOS {
                #expect(mac.macOSHasFans, "claimed macOS without it being true, \(context)")
            }
            if mac.modes.contains(1) {
                #expect(mac.load() != .none, "forced fans without an ownership record, \(context)")
                #expect(report.authority != .macOS && report.authority != .otherController, "\(context)")
            }
            if report.session == nil {
                #expect(report.phase != .active && report.phase != .protecting && report.phase != .waiting, "\(context)")
            }
            return false
        }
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
            case .releasing(let reason): isArmed = isArmed && reason.keepsSession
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

    /// Someone types `windlet adaptive`. By the time the app says yes, the request may be void.
    private static func askFromCommandLine(
        _ session: SimulatedSession, _ notes: inout Notes, seed: UInt64, using random: inout SeededGenerator
    ) async {
        let request = AdaptiveRequest(policy: .target(Double(Int.random(in: 60...85, using: &random))))
        let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)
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
        }
    }

    private static func disturb(
        _ session: SimulatedSession, _ notes: inout Notes, seed: UInt64, using random: inout SeededGenerator
    ) async {
        let mac = session.mac
        let fan = Int.random(in: 0...1, using: &random)
        switch Int.random(in: 0..<17, using: &random) {
        case 0:
            let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.map(\.key)
            let missing = Set(sensors.shuffled(using: &random).prefix(Int.random(in: 1...14, using: &random)))
            mac.configure { $0.missingSensors = missing }
        case 1, 2:
            let kind = Int.random(in: 0..<5, using: &random)
            mac.configure {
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
        default:
            await session.sleep(for: .seconds(Double.random(in: 1...20_000, using: &random)))
        }
    }
}
