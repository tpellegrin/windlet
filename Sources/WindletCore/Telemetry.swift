/// The hottest valid reading in one sensor group.
public struct GroupReading: Hashable, Codable, Sendable {
    public let group: SensorGroup
    public let celsius: Double
    /// The SMC key the reading came from.
    public let key: String

    public init(group: SensorGroup, celsius: Double, key: String) {
        self.group = group
        self.celsius = celsius
        self.key = key
    }
}

/// How many of the required sensors gave a usable reading.
public struct SensorCoverage: Hashable, Codable, Sendable {
    public let usable: Int
    public let required: Int

    public init(usable: Int, required: Int) {
        self.usable = usable
        self.required = required
    }

    public var isComplete: Bool { usable == required }

    /// "13 of 14 sensors"
    public var summary: String { "\(usable) of \(required) sensors" }
}

/// One fan's validated state.
public struct FanState: Hashable, Sendable {
    public let id: FanID
    public let limits: FanLimits
    public let mode: FanMode
    public let actualRPM: Double
    public let targetRPM: Double

    public init(id: FanID, limits: FanLimits, mode: FanMode, actualRPM: Double, targetRPM: Double) {
        self.id = id
        self.limits = limits
        self.mode = mode
        self.actualRPM = actualRPM
        self.targetRPM = targetRPM
    }
}

/// A reason not to trust a sample. The presence of any problem means "do not infer anything".
public enum TelemetryProblem: Hashable, Sendable {
    case readFailed(HardwareFailure)
    /// The sample was taken too long ago, or the clock says it comes from the future.
    case outdated
    /// Reading took so long that the values may no longer be true.
    case late
    /// Not newer than the sample before it.
    case outOfOrder
    /// Not one sensor of a required group could be read.
    case lostGroup(SensorGroup)
    case missingSensors([String])
    case implausible([String])
    /// Values that stopped changing. Live die sensors never hold still.
    case frozen([String])
    case fanUnreadable([FanID])
    case fanCountChanged(expected: Int, found: Int)
    /// Windlet has no evidence about this Mac's sensors.
    case unknownSensors

    /// Problems that already include their own waiting time, or that make the hardware map invalid.
    var needsNoRecheck: Bool {
        switch self {
        case .frozen, .fanCountChanged, .unknownSensors: true
        default: false
        }
    }

    /// The hottest sensor may be the one that is missing.
    var concernsSensors: Bool {
        switch self {
        case .lostGroup, .missingSensors, .implausible, .frozen, .unknownSensors: true
        case .readFailed, .outdated, .late, .outOfOrder, .fanUnreadable, .fanCountChanged: false
        }
    }

    public var summary: String {
        switch self {
        case .readFailed(let failure): "The sensors could not be read: \(failure.summary)."
        case .outdated: "The latest reading is too old."
        case .late: "Reading the sensors took too long."
        case .outOfOrder: "A reading arrived out of order."
        case .lostGroup(let group):
            "All \(group.title) temperature sensors are missing."
                + (group == .gpu ? " That also happens while the GPU is switched off." : "")
        case .missingSensors(let keys): "Missing sensors: \(keys.joined(separator: ", "))."
        case .implausible(let keys): "Implausible readings from \(keys.joined(separator: ", "))."
        case .frozen(let keys): "Readings stopped changing: \(keys.joined(separator: ", "))."
        case .fanUnreadable(let fans): "\(fans.map(\.description).joined(separator: " and ")) could not be read."
        case .fanCountChanged(let expected, let found): "Expected \(expected) fans but found \(found)."
        case .unknownSensors: "Windlet has no verified sensor map for this Mac."
        }
    }
}

/// The verdict on one sample.
public struct TelemetryAssessment: Hashable, Sendable {
    public let takenAt: MonotonicInstant?
    /// Valid group readings, for display even when the sample is incomplete.
    public let groups: [GroupReading]
    /// Nil if no sensor could be asked.
    public let coverage: SensorCoverage?
    public let fans: [FanState]
    public let problems: [TelemetryProblem]

    public init(
        takenAt: MonotonicInstant?,
        groups: [GroupReading] = [],
        coverage: SensorCoverage? = nil,
        fans: [FanState] = [],
        problems: [TelemetryProblem] = []
    ) {
        self.takenAt = takenAt
        self.groups = groups
        self.coverage = coverage
        self.fans = fans
        self.problems = problems
    }

    /// True only when every required sensor and every fan was read, on time, with credible values.
    public var isComplete: Bool { problems.isEmpty }

    /// Nil unless every required sensor has a usable reading. One missing sensor is enough: if it was
    /// the hottest, the highest of the others would look like a Mac that is cooling down.
    public var hottest: GroupReading? {
        guard groups.count == SensorGroup.allCases.count, !problems.contains(where: \.concernsSensors) else {
            return nil
        }
        return groups.max { $0.celsius < $1.celsius }
    }

    /// The same readings, with fan modes that were read more recently.
    public func updating(modes: [FanID: FanMode]) -> TelemetryAssessment {
        TelemetryAssessment(
            takenAt: takenAt, groups: groups, coverage: coverage,
            fans: fans.map { fan in
                guard let mode = modes[fan.id] else { return fan }
                return FanState(
                    id: fan.id, limits: fan.limits, mode: mode, actualRPM: fan.actualRPM, targetRPM: fan.targetRPM
                )
            },
            problems: problems
        )
    }
}

/// Turns raw samples into verdicts. Keeps just enough history to notice values that stopped moving.
public struct TelemetryAssessor: Sendable {
    public struct Limits: Sendable {
        /// Exclusive bounds. On the reference Mac unpowered blocks read 0 or about 8 °C, and all sensors of
        /// a GPU that is switched off read 9.2 °C.
        public var lowestCredible = 10.0
        public var highestCredible = 120.0
        public var maximumAge: Duration = .seconds(3)
        public var maximumReadTime: Duration = .seconds(1)
        /// On the reference Mac no required sensor repeated a value in more than 100 samples.
        public var frozenAfter: Duration = .seconds(10)
        public var frozenSamples = 5

        public init() {}
    }

    private struct Unchanged: Sendable {
        var value: Double
        var since: MonotonicInstant
        var samples: Int
    }

    private let limits: Limits
    private var lastStart: MonotonicInstant?
    private var unchanged: [String: Unchanged] = [:]

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// A sample that takes longer than this is discarded, so there is no point in finishing it.
    public var maximumReadTime: Duration { limits.maximumReadTime }

    /// Forget history after wake, rediscovery or any other break in continuity.
    public mutating func reset() {
        lastStart = nil
        unchanged = [:]
    }

    public func failure(_ failure: HardwareFailure) -> TelemetryAssessment {
        TelemetryAssessment(takenAt: nil, problems: [.readFailed(failure)])
    }

    public mutating func assess(
        _ sample: HardwareSample,
        inventory: HardwareInventory,
        now: MonotonicInstant
    ) -> TelemetryAssessment {
        // Values from a sample with doubtful timing are discarded, not merely flagged.
        if let problem = timingProblem(sample, now: now) {
            return TelemetryAssessment(takenAt: nil, problems: [problem])
        }
        lastStart = sample.startedAt

        var problems: [TelemetryProblem] = []
        if sample.reportedFanCount != inventory.fans.count {
            problems.append(.fanCountChanged(expected: inventory.fans.count, found: sample.reportedFanCount))
        }

        let (groups, coverage) = assessSensors(sample, inventory: inventory, problems: &problems)
        let fans = assessFans(sample, inventory: inventory, problems: &problems)
        return TelemetryAssessment(
            takenAt: sample.startedAt, groups: groups, coverage: coverage, fans: fans, problems: problems
        )
    }

    private func timingProblem(_ sample: HardwareSample, now: MonotonicInstant) -> TelemetryProblem? {
        if sample.startedAt > now || sample.finishedAt < sample.startedAt { return .outdated }
        if now.since(sample.startedAt) > limits.maximumAge { return .outdated }
        if sample.finishedAt.since(sample.startedAt) > limits.maximumReadTime { return .late }
        if let lastStart, sample.startedAt <= lastStart { return .outOfOrder }
        return nil
    }

    private mutating func assessSensors(
        _ sample: HardwareSample,
        inventory: HardwareInventory,
        problems: inout [TelemetryProblem]
    ) -> (groups: [GroupReading], coverage: SensorCoverage?) {
        guard let profile = inventory.profile, !inventory.sensors.isEmpty else {
            problems.append(.unknownSensors)
            return ([], nil)
        }

        let readings = Dictionary(sample.sensors.map { ($0.sensor, $0.celsius) }, uniquingKeysWith: { first, _ in first })
        var missing = inventory.missingSensors
        var implausible: [String] = []
        var frozen: [String] = []
        var valid: [SensorGroup: GroupReading] = [:]

        for sensor in inventory.sensors {
            guard case .success(let celsius)? = readings[sensor] else {
                unchanged[sensor.key] = nil
                missing.append(sensor)
                continue
            }
            guard celsius.isFinite, celsius > limits.lowestCredible, celsius < limits.highestCredible else {
                unchanged[sensor.key] = nil
                implausible.append(sensor.key)
                continue
            }
            if isFrozen(sensor.key, celsius, at: sample.startedAt) {
                frozen.append(sensor.key)
                continue
            }
            if celsius > valid[sensor.group]?.celsius ?? -.infinity {
                valid[sensor.group] = GroupReading(group: sensor.group, celsius: celsius, key: sensor.key)
            }
        }

        // A whole group going quiet is reported as such: it is the case most easily mistaken for cooling.
        let lostGroups = SensorGroup.allCases.filter { valid[$0] == nil }
        for group in lostGroups where !frozen.contains(where: { key in inventory.sensors.contains { $0.key == key && $0.group == group } }) {
            problems.append(.lostGroup(group))
        }
        let missingKeys = missing.filter { !lostGroups.contains($0.group) }.map(\.key)
        if !missingKeys.isEmpty { problems.append(.missingSensors(missingKeys)) }
        if !implausible.isEmpty { problems.append(.implausible(implausible)) }
        if !frozen.isEmpty { problems.append(.frozen(frozen)) }
        // Every required sensor ends up in exactly one of these lists, or is usable.
        let unusable = missing.count + implausible.count + frozen.count
        let required = profile.requiredSensors.count
        return (
            valid.values.sorted { $0.group < $1.group },
            SensorCoverage(usable: max(0, required - unusable), required: required)
        )
    }

    private mutating func isFrozen(_ key: String, _ value: Double, at instant: MonotonicInstant) -> Bool {
        guard var entry = unchanged[key], entry.value == value else {
            unchanged[key] = Unchanged(value: value, since: instant, samples: 1)
            return false
        }
        entry.samples += 1
        unchanged[key] = entry
        return entry.samples >= limits.frozenSamples && instant.since(entry.since) >= limits.frozenAfter
    }

    private func assessFans(
        _ sample: HardwareSample,
        inventory: HardwareInventory,
        problems: inout [TelemetryProblem]
    ) -> [FanState] {
        var states: [FanState] = []
        var unreadable: [FanID] = []
        for descriptor in inventory.fans {
            guard
                let fan = sample.fans.first(where: { $0.id == descriptor.id }),
                case .success(let mode) = fan.mode,
                case .success(let actual) = fan.actualRPM,
                case .success(let target) = fan.targetRPM,
                actual.isFinite, actual >= 0, actual <= descriptor.limits.maximum * 1.3,
                target.isFinite, target >= 0, target <= descriptor.limits.maximum * 1.3
            else {
                unreadable.append(descriptor.id)
                continue
            }
            states.append(FanState(
                id: descriptor.id,
                limits: descriptor.limits,
                mode: mode,
                actualRPM: actual,
                targetRPM: target
            ))
        }
        if !unreadable.isEmpty { problems.append(.fanUnreadable(unreadable)) }
        return states
    }
}
