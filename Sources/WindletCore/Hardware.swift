/// Zero-based fan index, as the SMC numbers them.
public struct FanID: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let index: Int

    public init(_ index: Int) {
        self.index = index
    }

    /// The name shown to people. Windlet does not claim to know which fan is on which side.
    public var description: String { "Fan \(index + 1)" }

    public static func < (left: FanID, right: FanID) -> Bool { left.index < right.index }
}

/// The speed range one fan reports for itself. Never assumed, always read from the fan.
public struct FanLimits: Hashable, Codable, Sendable {
    public let minimum: Double
    public let maximum: Double

    /// Returns nil unless both ends are finite and describe a range a laptop fan could have.
    public init?(minimum: Double, maximum: Double) {
        guard minimum.isFinite, maximum.isFinite, minimum >= 300, maximum <= 20_000, maximum - minimum >= 200 else {
            return nil
        }
        self.minimum = minimum
        self.maximum = maximum
    }

    /// Maps a cooling demand of 0...1 onto this fan's own range.
    public func rpm(forDemand demand: Double) -> Double {
        minimum + min(max(demand, 0), 1) * (maximum - minimum)
    }

    public func demand(forRPM rpm: Double) -> Double {
        min(max((rpm - minimum) / (maximum - minimum), 0), 1)
    }

    public func clamp(_ rpm: Double) -> Double {
        min(max(rpm, minimum), maximum)
    }
}

public enum FanMode: Hashable, Codable, Sendable {
    /// macOS and the fan firmware choose the speed.
    case automatic
    /// macOS has the fan here as well. The reference Mac reports this while macOS lets its fans rest.
    ///
    /// Apple documents none of these values. What is known about them is in docs/validation.md.
    case system
    /// Software has taken the fan over.
    case forced
    /// A value Windlet does not understand. Always treated as uncertain, never as automatic.
    case unrecognized(UInt64)

    /// Whether macOS has the fan. This is the only place that decides it.
    public var belongsToMacOS: Bool {
        switch self {
        case .automatic, .system: true
        case .forced, .unrecognized: false
        }
    }
}

public enum SensorGroup: String, Codable, Sendable, CaseIterable, Comparable {
    case cpu
    case gpu

    public var title: String { self == .cpu ? "CPU" : "GPU" }

    public static func < (left: SensorGroup, right: SensorGroup) -> Bool { left.rawValue < right.rawValue }
}

public struct SensorDescriptor: Hashable, Codable, Sendable {
    /// Four-character SMC key.
    public let key: String
    public let group: SensorGroup

    public init(key: String, group: SensorGroup) {
        self.key = key
        self.group = group
    }
}

public struct FanDescriptor: Hashable, Codable, Sendable {
    public let id: FanID
    public let limits: FanLimits

    public init(id: FanID, limits: FanLimits) {
        self.id = id
        self.limits = limits
    }
}

/// Which Mac this is, and which system and firmware it runs.
public struct HostIdentity: Hashable, Codable, Sendable {
    public var model: String
    public var systemVersion: String
    public var systemBuild: String
    public var firmware: String?

    public init(model: String, systemVersion: String, systemBuild: String, firmware: String? = nil) {
        self.model = model
        self.systemVersion = systemVersion
        self.systemBuild = systemBuild
        self.firmware = firmware
    }
}

/// What discovery found and validated. Cached between reads and rebuilt on wake or after errors.
public struct HardwareInventory: Hashable, Sendable {
    public var fans: [FanDescriptor]
    /// Sensors that exist on this Mac with the expected type and size.
    public var sensors: [SensorDescriptor]
    /// Sensors the model's profile requires but this Mac did not provide in usable form.
    public var missingSensors: [SensorDescriptor]
    /// The matching model profile, or nil when Windlet has no evidence for this Mac.
    public var profile: ModelProfile?

    public init(
        fans: [FanDescriptor],
        sensors: [SensorDescriptor],
        missingSensors: [SensorDescriptor] = [],
        profile: ModelProfile?
    ) {
        self.fans = fans
        self.sensors = sensors
        self.missingSensors = missingSensors
        self.profile = profile
    }
}

/// Why one exchange with the fan hardware failed.
public enum HardwareFailure: Error, Hashable, Sendable {
    /// IOKit refused or failed the call.
    case transport(Int32)
    /// The SMC answered with an error result.
    case device(UInt8)
    /// The answer had the wrong length, type or size.
    case malformed(String)
    case unavailable

    public var summary: String {
        switch self {
        case .transport(let code): "IOKit error 0x\(String(UInt32(bitPattern: code), radix: 16))"
        case .device(let result): "SMC result 0x\(String(result, radix: 16))"
        case .malformed(let detail): "malformed response (\(detail))"
        case .unavailable: "not available"
        }
    }
}

public struct SensorSample: Hashable, Sendable {
    public let sensor: SensorDescriptor
    public let celsius: Result<Double, HardwareFailure>

    public init(sensor: SensorDescriptor, celsius: Result<Double, HardwareFailure>) {
        self.sensor = sensor
        self.celsius = celsius
    }
}

public struct FanSample: Hashable, Sendable {
    public let id: FanID
    public let mode: Result<FanMode, HardwareFailure>
    public let actualRPM: Result<Double, HardwareFailure>
    /// The target the fan itself reports, which is not necessarily the one Windlet asked for.
    public let targetRPM: Result<Double, HardwareFailure>

    public init(
        id: FanID,
        mode: Result<FanMode, HardwareFailure>,
        actualRPM: Result<Double, HardwareFailure>,
        targetRPM: Result<Double, HardwareFailure>
    ) {
        self.id = id
        self.mode = mode
        self.actualRPM = actualRPM
        self.targetRPM = targetRPM
    }
}

/// Everything read from the hardware in one cycle, with the times that bracket the reads.
public struct HardwareSample: Hashable, Sendable {
    public let startedAt: MonotonicInstant
    public let finishedAt: MonotonicInstant
    public let reportedFanCount: Int
    public let sensors: [SensorSample]
    public let fans: [FanSample]

    public init(
        startedAt: MonotonicInstant,
        finishedAt: MonotonicInstant,
        reportedFanCount: Int,
        sensors: [SensorSample],
        fans: [FanSample]
    ) {
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.reportedFanCount = reportedFanCount
        self.sensors = sensors
        self.fans = fans
    }
}

/// Read access to the fan hardware. Deliberately has no way to change anything.
public protocol FanHardwareReading: Sendable {
    func discover() throws(HardwareFailure) -> HardwareInventory
    /// Reads every sensor and fan once. Asks before each one whether to go on; the readings it then
    /// leaves out count as failed.
    func sample(
        _ inventory: HardwareInventory, while shouldContinue: () -> Bool
    ) throws(HardwareFailure) -> HardwareSample
    func mode(of fan: FanID) throws(HardwareFailure) -> FanMode
    func target(of fan: FanID) throws(HardwareFailure) -> Double
}

extension FanHardwareReading {
    public func sample(_ inventory: HardwareInventory) throws(HardwareFailure) -> HardwareSample {
        try sample(inventory, while: { true })
    }
}

/// The only three things Windlet can ever do to a fan. Held by the control service alone.
public protocol FanHardwareWriting: Sendable {
    /// Succeeds if a write could be made right now. Changes nothing.
    func checkAccess() throws(HardwareFailure)
    func takeControl(of fan: FanID) throws(HardwareFailure)
    func setTarget(_ rpm: Double, of fan: FanDescriptor) throws(HardwareFailure)
    func returnToAutomatic(_ fan: FanID) throws(HardwareFailure)
}

public enum PowerSource: String, Codable, Sendable {
    case adapter
    case battery
    case unknown
}

/// Apple's own judgement of thermal pressure, from `ProcessInfo.thermalState`.
public enum ThermalPressure: String, Codable, Sendable, CaseIterable, Comparable {
    case nominal, fair, serious, critical

    private var level: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    public static func < (left: ThermalPressure, right: ThermalPressure) -> Bool { left.level < right.level }
}

/// Facts about the Mac, outside the fans and sensors, that a decision may depend on.
public struct HostConditions: Hashable, Sendable {
    public var power: PowerSource
    public var pressure: ThermalPressure
    /// The user at the screen, or nil at the login window.
    public var activeUser: UInt32?

    public init(power: PowerSource = .adapter, pressure: ThermalPressure = .nominal, activeUser: UInt32? = nil) {
        self.power = power
        self.pressure = pressure
        self.activeUser = activeUser
    }
}

public protocol HostMonitoring: Sendable {
    func conditions() -> HostConditions
    /// Whether the old macfan service is running. Costs a process scan, so it is asked rarely.
    func isLegacyControllerRunning() -> Bool
}
