import Foundation
import os
import WindletCore
import WindletHardware
import WindletService

/// A pretend 16-inch MacBook Pro that speaks the real 80-byte SMC messages.
///
/// It sits below the production codec, fan adapter and service, so a simulated run exercises the
/// same code a real one would. Its physics are invented: good enough to have heat, lag and noise
/// to react to, and no basis for predicting real temperatures, noise or battery life.
public final class SimulatedMac: Sendable {
    public struct Write: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case takeControl
            case returnToAutomatic
            case target(Double)
        }

        public let startedAt: Duration
        /// When the call returned.
        public let at: Duration
        public let fan: Int
        public let kind: Kind
    }

    /// Ways to misbehave. Each one is something a device, a cable of assumptions or another
    /// program could do.
    public struct Faults: Sendable {
        /// Accepts targets but keeps the old one.
        public var discardsTargetOf: Set<Int> = []
        /// Reports the right target while turning at this speed regardless.
        public var stuckSpeed: [Int: Double] = [:]
        /// Answers with an error instead of taking the fan over.
        public var refusesControlOf: Set<Int> = []
        /// Accepts the change to forced mode without making it.
        public var ignoresControlOf: Set<Int> = []
        /// Answers with an error, or accepts and does nothing, when asked for automatic mode.
        public var refusesReturnOf: Set<Int> = []
        public var ignoresReturnOf: Set<Int> = []
        public var refusesTargetOf: Set<Int> = []
        /// Reports this mode, whatever it really is.
        public var reportedMode: [Int: UInt8] = [:]
        /// Single looks at a fan that go wrong: the ones right before a target, and the ones that wait
        /// for its return. The complete reading of a cycle stays as it is.
        public var looksBeforeTarget: [Int: Looks] = [:]
        public var looksAtReturn: [Int: Looks] = [:]

        public var missingSensors: Set<String> = []
        public var sensorOverrides: [String: Float] = [:]
        public var isFrozen = false
        /// Every answer has this many bytes.
        public var answerLength: Int?
        /// Every call fails in IOKit.
        public var isUnreachable = false
        /// Only the connection for reading, or only the one for writing, fails. They are separate.
        public var isUnreadable = false
        public var isUnwritable = false
        public var reportedFanCount: Int?
        /// Simulated time each call takes.
        public var latency: Duration = .microseconds(50)
        /// Additional simulated time each write takes.
        public var writeLatency: Duration = .zero

        public init() {}
    }

    struct Fan {
        /// What the reference Mac reports while macOS lets a fan rest. A turning fan reports 0.
        static let atRest: UInt8 = 3

        let limits: FanLimits
        var speed: Double
        var target: Double
        var mode = Fan.atRest
        var startDelay = 0.0
    }

    struct State {
        var clock: Duration = .seconds(1000)
        /// When the call that is being answered began.
        var callStartedAt: Duration = .zero
        var asleep: Duration = .zero
        var fans: [Fan]
        var thermal: ThermalModel
        var faults = Faults()
        var conditions = HostConditions(power: .adapter, pressure: .nominal, activeUser: SimulatedMac.user)
        var isLegacyControllerRunning = false
        var writes: [Write] = []
        /// The last command each fan got about its mode, and its place among the writes.
        var modeCommands: [Int: (number: Int, isForced: Bool)] = [:]
        var falseLooks: [FalseLook] = []
        var fansTakenElsewhere: Set<Int> = []
        var readings: [String: Float] = [:]
        var forcedTime: Duration = .zero
        var storedOwnership = StoredOwnership.none
        var canStoreOwnership = true
        /// Blocks the calling thread for real, to test supervision of a stuck call.
        var gate: DispatchSemaphore?
        var blockedCalls = 0
    }

    public static let user: UInt32 = 501
    public static let host = HostIdentity(
        model: ModelProfile.macBookPro16M1Max.model,
        systemVersion: "simulated",
        systemBuild: "SIM",
        firmware: nil
    )
    public static let bootSession = "simulated-boot"

    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter thermalSpeed: how many times faster than usual this Mac heats up and cools down.
    public init(seed: UInt64 = 1, thermalSpeed: Double = 1) {
        let limits = [
            FanLimits(minimum: 1499, maximum: 5348)!,
            FanLimits(minimum: 1499, maximum: 5776)!,
        ]
        state = OSAllocatedUnfairLock(initialState: State(
            fans: limits.map { Fan(limits: $0, speed: 0, target: 0) },
            thermal: ThermalModel(seed: seed, speed: thermalSpeed)
        ))
        state.withLock { $0.refreshReadings() }
    }

    // MARK: - Steering

    public func configure(_ change: @Sendable (inout Faults) -> Void) {
        state.withLock { change(&$0.faults) }
    }

    public func setConditions(_ change: @Sendable (inout HostConditions) -> Void) {
        state.withLock { change(&$0.conditions) }
    }

    /// Pins the hottest sensor of each group instead of letting the physics decide.
    public func setTemperatures(cpu: Double, gpu: Double) {
        state.withLock {
            $0.thermal.pinned = (cpu, gpu)
            $0.refreshReadings()
        }
    }

    /// Lets the physics decide, driven by this much heat.
    ///
    /// - Parameter burstWatts: CPU heat that comes and goes. 10 W swings the hottest CPU sensor by
    ///   about 2 °C around its average, as light use did on the reference Mac.
    public func setLoad(cpuWatts: Double, gpuWatts: Double, burstWatts: Double = 0) {
        state.withLock {
            $0.thermal.pinned = nil
            $0.thermal.cpuWatts = cpuWatts
            $0.thermal.gpuWatts = gpuWatts
            $0.thermal.burstWatts = burstWatts
        }
    }

    public func setLegacyControllerRunning(_ isRunning: Bool) {
        state.withLock { $0.isLegacyControllerRunning = isRunning }
    }

    /// The firmware, or anyone else, puts a fan back into automatic mode.
    public func reclaimFan(_ index: Int) {
        state.withLock {
            $0.fans[index].mode = 0
            $0.fansTakenElsewhere.remove(index)
        }
    }

    /// Another program takes both fans.
    public func takeFansElsewhere(rpm: Double) {
        state.withLock { state in
            for index in state.fans.indices {
                state.fans[index].mode = 1
                state.fans[index].target = state.fans[index].limits.clamp(rpm)
                state.fansTakenElsewhere.insert(index)
            }
        }
    }

    /// The fans that program still has. The service cannot know this. It only sees their modes.
    public var fansTakenElsewhere: Set<Int> { state.withLock { $0.fansTakenElsewhere } }

    /// Starts blocking every hardware call until the returned function is called.
    public func blockCalls() -> @Sendable () -> Void {
        let gate = DispatchSemaphore(value: 0)
        state.withLock { $0.gate = gate }
        return { [state] in
            state.withLock { $0.gate = nil }
            for _ in 0..<64 { gate.signal() }
        }
    }

    public func advance(by duration: Duration) {
        state.withLock { $0.advance(by: duration.inSeconds) }
    }

    /// Time passes, but nothing runs: neither fans, nor sensors, nor the control loop.
    public func sleep(for duration: Duration) {
        state.withLock {
            $0.clock += duration
            $0.asleep += duration
        }
    }

    // MARK: - Observing

    public var writes: [Write] { state.withLock { $0.writes } }
    /// Every look that a fault has falsified, so that a test can tell that its fault did happen.
    public var falseLooks: [FalseLook] { state.withLock { $0.falseLooks } }
    /// Calls that ran into `blockCalls()`.
    public var blockedCalls: Int { state.withLock { $0.blockedCalls } }
    public var modes: [UInt8] { state.withLock { $0.fans.map(\.mode) } }
    /// Whether macOS really has every fan, whatever the fans report.
    public var macOSHasFans: Bool { state.withLock { $0.fans.allSatisfy { $0.mode != 1 } } }
    public var speeds: [Double] { state.withLock { $0.fans.map(\.speed) } }
    public var targets: [Double] { state.withLock { $0.fans.map(\.target) } }
    /// Time during which at least one fan was in forced mode.
    public var forcedTime: Duration { state.withLock { $0.forcedTime } }
    public var elapsed: Duration { state.withLock { $0.clock } }
    public var hottest: Double { state.withLock { Double($0.readings.values.max() ?? 0) } }

    func look(at fan: Int, since earlierWrites: Int) -> Looks.Answer {
        state.withLock { $0.look(at: fan, since: earlierWrites) }
    }
}

// MARK: - The SMC, as seen through its messages

extension SimulatedMac: SMCReadTransport, SMCWriteTransport {
    private static let missingKeyResult: UInt8 = 0x84
    private static let refusedResult: UInt8 = 0x82

    private static let unreachable = HardwareFailure.transport(-536_870_185)

    public func exchange(_ request: SMCReadRequest) throws(HardwareFailure) -> [UInt8] {
        try respond(to: request.message.bytes, unless: \.isUnreadable)
    }

    public func checkAccess() throws(HardwareFailure) {
        if state.withLock({ $0.faults.isUnreachable || $0.faults.isUnwritable }) { throw Self.unreachable }
    }

    public func submit(_ request: SMCWriteRequest) throws(HardwareFailure) -> [UInt8] {
        try respond(to: request.message.bytes, unless: \.isUnwritable)
    }

    /// Parses the raw request itself instead of using the codec under test.
    private func respond(
        to bytes: [UInt8], unless isClosed: @Sendable (Faults) -> Bool
    ) throws(HardwareFailure) -> [UInt8] {
        if let gate = state.withLock({ state in
            if state.gate != nil { state.blockedCalls += 1 }
            return state.gate
        }) { gate.wait() }
        let answer: Result<[UInt8], HardwareFailure> = state.withLock { state in
            state.callStartedAt = state.clock
            state.clock += state.faults.latency
            if bytes.count > 42, bytes[42] == 6 { state.clock += state.faults.writeLatency }
            if state.faults.isUnreachable || isClosed(state.faults) { return .failure(Self.unreachable) }
            guard bytes.count == 80 else { return .failure(.transport(-536_870_206)) }

            let key = String(decoding: bytes[0..<4].reversed(), as: UTF8.self)
            var answer: [UInt8]
            switch bytes[42] {
            case 9: answer = state.describe(key)
            case 5: answer = state.read(key, size: Int(bytes[28]))
            case 6: answer = state.write(key, payload: Array(bytes[48..<(48 + Int(min(bytes[28], 32)))]))
            default: answer = State.answer(result: 0x89)
            }
            if let length = state.faults.answerLength {
                answer = Array((answer + [UInt8](repeating: 0, count: 80)).prefix(length))
            }
            return .success(answer)
        }
        return try answer.get()
    }
}

extension SimulatedMac.State {
    static func answer(result: UInt8 = 0, type: String = "", size: Int = 0, payload: [UInt8] = []) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 80)
        bytes[28] = UInt8(size)
        for (index, byte) in type.utf8.reversed().enumerated() { bytes[32 + index] = byte }
        bytes[40] = result
        for (index, byte) in payload.enumerated() { bytes[48 + index] = byte }
        return bytes
    }

    private func value(of key: String) -> (type: String, payload: [UInt8])? {
        func float(_ value: Double) -> (String, [UInt8]) {
            let pattern = Float(value).bitPattern
            return ("flt ", (0..<4).map { UInt8(truncatingIfNeeded: pattern >> (8 * $0)) })
        }
        if key == "FNum" { return ("ui8 ", [UInt8(faults.reportedFanCount ?? fans.count)]) }
        if key.hasPrefix("F"), let index = Int(key.dropFirst().prefix(1)), fans.indices.contains(index) {
            let fan = fans[index]
            switch key.suffix(2) {
            case "Ac": return float(fan.speed)
            case "Mn": return float(fan.limits.minimum)
            case "Mx": return float(fan.limits.maximum)
            case "Tg": return float(fan.target)
            case "Md": return ("ui8 ", [faults.reportedMode[index] ?? fan.mode])
            default: return nil
            }
        }
        guard !faults.missingSensors.contains(key) else { return nil }
        return (faults.sensorOverrides[key] ?? readings[key]).map { float(Double($0)) }
    }

    func describe(_ key: String) -> [UInt8] {
        guard let value = value(of: key) else { return Self.answer(result: 0x84) }
        return Self.answer(type: value.type, size: value.payload.count)
    }

    func read(_ key: String, size: Int) -> [UInt8] {
        guard let value = value(of: key), value.payload.count == size else { return Self.answer(result: 0x84) }
        return Self.answer(payload: value.payload)
    }

    mutating func write(_ key: String, payload: [UInt8]) -> [UInt8] {
        guard key.hasPrefix("F"), let index = Int(key.dropFirst().prefix(1)), fans.indices.contains(index) else {
            return Self.answer(result: 0x84)
        }
        switch key.suffix(2) {
        case "Md" where payload == [1]:
            note(.takeControl, of: index)
            if faults.refusesControlOf.contains(index) { return Self.answer(result: 0x82) }
            if !faults.ignoresControlOf.contains(index) { change(index, toMode: 1) }
        case "Md" where payload == [0]:
            note(.returnToAutomatic, of: index)
            if faults.refusesReturnOf.contains(index) { return Self.answer(result: 0x82) }
            if !faults.ignoresReturnOf.contains(index) { change(index, toMode: 0) }
        case "Tg" where payload.count == 4:
            let pattern = payload.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            let rpm = Double(Float(bitPattern: pattern))
            note(.target(rpm), of: index)
            if faults.refusesTargetOf.contains(index) { return Self.answer(result: 0x82) }
            if !faults.discardsTargetOf.contains(index) { fans[index].target = rpm }
        default:
            return Self.answer(result: 0x82)
        }
        return Self.answer()
    }

    private mutating func change(_ fan: Int, toMode mode: UInt8) {
        fans[fan].mode = mode
        fansTakenElsewhere.remove(fan)
    }

    private mutating func note(_ kind: SimulatedMac.Write.Kind, of fan: Int) {
        switch kind {
        case .takeControl: modeCommands[fan] = (writes.count, isForced: true)
        case .returnToAutomatic: modeCommands[fan] = (writes.count, isForced: false)
        case .target: break
        }
        writes.append(SimulatedMac.Write(startedAt: callStartedAt, at: clock, fan: fan, kind: kind))
    }
}

// MARK: - Everything else the service depends on

extension SimulatedMac: HostMonitoring, OwnershipRecords {
    public func conditions() -> HostConditions { state.withLock { $0.conditions } }
    public func isLegacyControllerRunning() -> Bool { state.withLock { $0.isLegacyControllerRunning } }

    public func load() -> StoredOwnership { state.withLock { $0.storedOwnership } }

    public func save(_ record: OwnershipRecord) throws {
        try state.withLock {
            guard $0.canStoreOwnership else { throw CocoaError(.fileWriteNoPermission) }
            $0.storedOwnership = .record(record)
        }
    }

    public func clear() throws { state.withLock { $0.storedOwnership = .none } }

    public func setStoredOwnership(_ stored: StoredOwnership, isWritable: Bool = true) {
        state.withLock {
            $0.storedOwnership = stored
            $0.canStoreOwnership = isWritable
        }
    }

    private struct Clock: MonotonicClock {
        let mac: SimulatedMac
        let countsSleep: Bool

        func now() -> MonotonicInstant {
            mac.state.withLock { MonotonicInstant(countsSleep ? $0.clock : $0.clock - $0.asleep) }
        }
    }

    public var clock: any MonotonicClock { Clock(mac: self, countsSleep: true) }
    public var awakeClock: any MonotonicClock { Clock(mac: self, countsSleep: false) }

    /// The production service on top of this Mac.
    ///
    /// - Parameters:
    ///   - canWrite: false for a process without the right to change anything.
    ///   - records: by default this Mac's record, or none for a process that only monitors.
    public func makeService(
        blockers: [ControlBlocker] = [],
        supervisedLimit: Duration? = nil,
        canWrite: Bool = true,
        records: (any OwnershipRecords)? = nil,
        bootSession: String? = SimulatedMac.bootSession,
        needsSleepWarnings: Bool = false,
        tuning: AdaptiveTuning = AdaptiveTuning(),
        log: @escaping @Sendable (ServiceEvent) -> Void = { _ in }
    ) -> ControlService {
        var configuration = ControlService.Configuration(
            source: .simulation,
            host: Self.host,
            bootSession: bootSession,
            standingBlockers: blockers,
            supervisedLimit: supervisedLimit
        )
        configuration.needsSleepWarnings = needsSleepWarnings
        configuration.tuning = tuning
        return makeService(configuration: configuration, canWrite: canWrite, records: records, log: log)
    }

    public func makeService(
        configuration: ControlService.Configuration,
        canWrite: Bool = true,
        records: (any OwnershipRecords)? = nil,
        log: @escaping @Sendable (ServiceEvent) -> Void = { _ in }
    ) -> ControlService {
        ControlService(
            configuration: configuration,
            reader: SimulatedReader(self),
            writer: canWrite ? SMCFanWriter(transport: self) : nil,
            host: self,
            records: records ?? (canWrite ? self : NoOwnershipRecords()),
            clock: clock,
            awakeClock: awakeClock,
            log: log
        )
    }
}
