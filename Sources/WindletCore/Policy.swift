/// What the owner of the Mac asked Adaptive to do. Every value is validated on creation and again
/// when decoded, so an out-of-range or non-finite policy cannot exist inside the service.
public struct AdaptivePolicy: Hashable, Sendable {
    /// Below 60 °C a target would keep the fans under Windlet's control during ordinary light use.
    public static let targetRange: ClosedRange<Double> = 60...85
    /// Light use on the reference Mac held the hottest CPU sensor between 62 and 74 °C.
    public static let defaultTarget: Double = 75

    public let targetCelsius: Double
    public let style: ResponseStyle
    /// When false, macOS keeps the fans whenever the Mac runs on battery.
    public let runsOnBattery: Bool

    public init(
        targetCelsius: Double = AdaptivePolicy.defaultTarget,
        style: ResponseStyle = .balanced,
        runsOnBattery: Bool = false
    ) throws(PolicyError) {
        guard targetCelsius.isFinite else { throw .notANumber }
        guard Self.targetRange.contains(targetCelsius) else { throw .targetOutOfRange(targetCelsius) }
        self.targetCelsius = targetCelsius
        self.style = style
        self.runsOnBattery = runsOnBattery
    }

    private init() {
        targetCelsius = Self.defaultTarget
        style = .balanced
        runsOnBattery = false
    }

    public static let standard = AdaptivePolicy()
}

public enum ResponseStyle: String, Codable, Sendable, CaseIterable {
    case balanced
    /// Speeds up half as fast and normally uses at most 60 % of each fan's range, or as much as macOS
    /// used when Windlet took over, whichever is more. Maximum cooling ignores this limit.
    case quiet
}

public enum PolicyError: Error, Hashable, Sendable {
    case notANumber
    case targetOutOfRange(Double)

    public var message: String {
        let range = AdaptivePolicy.targetRange
        switch self {
        case .notANumber:
            return "The target must be a number."
        case .targetOutOfRange:
            return "The target must be between \(Int(range.lowerBound)) and \(Int(range.upperBound)) °C."
        }
    }
}

extension AdaptivePolicy: Codable {
    private enum CodingKeys: String, CodingKey {
        case targetCelsius, style, runsOnBattery
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let target = try container.decode(Double.self, forKey: .targetCelsius)
        do {
            self = try AdaptivePolicy(
                targetCelsius: target,
                style: container.decode(ResponseStyle.self, forKey: .style),
                runsOnBattery: container.decode(Bool.self, forKey: .runsOnBattery)
            )
        } catch let error as PolicyError {
            throw DecodingError.dataCorruptedError(forKey: .targetCelsius, in: container, debugDescription: error.message)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(targetCelsius, forKey: .targetCelsius)
        try container.encode(style, forKey: .style)
        try container.encode(runsOnBattery, forKey: .runsOnBattery)
    }
}
