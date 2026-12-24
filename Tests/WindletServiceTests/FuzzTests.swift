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
        ]
        for code in expected { #expect(seen[code, default: 0] > 0, "never saw \(code)") }
        print("Fuzz coverage:", seen.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }

    /// Returns a code for everything that happened.
    private static func scenario(seed: UInt64) async -> [String] {
        var random = SeededGenerator(seed: seed &* 7919)
        let session = SimulatedSession(seed: seed)
        let mac = session.mac
        await session.start()

        for _ in 0..<40 {
            // Usually things are fine first, so that there is something at stake.
            if Int.random(in: 0..<5, using: &random) > 0 { await settle(session, using: &random) }
            await run(session, for: Double.random(in: 5...90, using: &random), seed: seed)
            await disturb(session, using: &random)
            await run(session, for: Double.random(in: 1...40, using: &random), seed: seed)
        }

        // Whatever happened, once the hardware works again the fans can always be returned.
        mac.configure { $0 = SimulatedMac.Faults() }
        mac.setConditions { $0.activeUser = SimulatedMac.user }
        await session.send(.release(quitting: false))
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS }, "seed \(seed)")
        #expect(mac.modes == [0, 0], "seed \(seed)")
        #expect(mac.load() == .none, "seed \(seed)")

        return await session.events.compactMap {
            switch $0.event {
            case .tookOver: "took-over"
            case .protecting: "protecting"
            case .handoffConfirmed: "confirmed"
            case .fansTakenAfterReturn: "taken-after-return"
            case .handoffUnconfirmed: "unconfirmed"
            case .releasing(let reason): reason.code
            case .sessionBegan, .sessionEnded, .recordClearFailed: nil
            }
        }
    }

    private static func run(_ session: SimulatedSession, for seconds: Double, seed: UInt64) async {
        let mac = session.mac
        let context = "seed \(seed) at \(await session.elapsed.inSeconds) s"
        await session.run(for: .seconds(seconds)) { report in
            if report.authority == .macOS {
                #expect(mac.modes == [0, 0], "claimed macOS without it being true, \(context)")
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

    /// Working hardware, someone at the screen, and a session on a random load.
    private static func settle(_ session: SimulatedSession, using random: inout SeededGenerator) async {
        let mac = session.mac
        mac.configure { $0 = SimulatedMac.Faults() }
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
        _ = try? await session.begin(policy)
    }

    private static func disturb(_ session: SimulatedSession, using random: inout SeededGenerator) async {
        let mac = session.mac
        let fan = Int.random(in: 0...1, using: &random)
        switch Int.random(in: 0..<14, using: &random) {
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
            let isUnreachable = Bool.random(using: &random)
            mac.configure {
                $0.latency = .seconds(latency)
                $0.isUnreachable = isUnreachable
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
            await session.restartService()
        case 11:
            await session.send(.release(quitting: false))
        case 12:
            await session.hangApp()
            await run(session, for: 12, seed: 0)
            await session.crashApp()
            await session.launchApp()
        default:
            await session.sleep(for: .seconds(Double.random(in: 1...20_000, using: &random)))
        }
    }
}
