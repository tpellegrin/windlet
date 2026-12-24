/// What Windlet knows about one Mac model, and where that knowledge comes from.
public struct ModelProfile: Hashable, Sendable {
    public let model: String
    public let marketingName: String
    public let fanCount: Int
    /// Sensors that must all be present and fresh before and during fan control.
    public let requiredSensors: [SensorDescriptor]
    /// Above this reading, ramping is skipped and both fans go straight to maximum.
    ///
    /// This is not a hardware limit. It is the top of the range these sensors reached on the
    /// reference Mac under macOS's own control, so it marks "as hot as normal use gets".
    public let extremeCelsius: Double

    public init(
        model: String,
        marketingName: String,
        fanCount: Int,
        requiredSensors: [SensorDescriptor],
        extremeCelsius: Double
    ) {
        self.model = model
        self.marketingName = marketingName
        self.fanCount = fanCount
        self.requiredSensors = requiredSensors
        self.extremeCelsius = extremeCelsius
    }

    public static func known(for model: String) -> ModelProfile? {
        all.first { $0.model == model }
    }

    public static let all: [ModelProfile] = [.macBookPro16M1Max]

    /// 16-inch MacBook Pro (2021), M1 Max.
    ///
    /// The groups come from a read-only observation on this model (macOS 27.2, 24 December 2026):
    /// under CPU load the CPU keys rose 17 to 27 °C while the GPU keys rose 7 to 8 °C, and under GPU
    /// load the GPU keys rose 24 to 26 °C. The same keys are labelled CPU and GPU for M1-generation
    /// Macs in exelban/stats. See docs/validation.md for the numbers and their limits.
    public static let macBookPro16M1Max = ModelProfile(
        model: "MacBookPro18,2",
        marketingName: "16-inch MacBook Pro (2021, M1 Max)",
        fanCount: 2,
        requiredSensors: [
            "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0T", "Tp0X", "Tp0b",
        ].map { SensorDescriptor(key: $0, group: .cpu) } + [
            "Tg05", "Tg0D", "Tg0L", "Tg0T",
        ].map { SensorDescriptor(key: $0, group: .gpu) },
        extremeCelsius: 95
    )
}
