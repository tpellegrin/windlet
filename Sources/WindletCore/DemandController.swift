/// A bounded proportional-integral controller with separate rise and fall limits.
///
/// Works in "demand": 0 is each fan's own minimum, 1 its own maximum. Gains and rates start from
/// the values macfan used on the same Mac model.
public struct DemandController: Sendable {
    public struct Gains: Sendable {
        /// Demand per °C above target.
        public var proportional = 0.08
        /// Time for the integral term to repeat the proportional response.
        public var integralTime: Duration = .seconds(60)
        /// macfan allowed +250 RPM and -125 RPM per 2 s step on a range of 3,849 RPM.
        public var risePerSecond = 0.0325
        public var fallPerSecond = 0.01625
        /// The longest step the integral may cover, so a delayed cycle cannot cause a jump.
        public var maximumStep: Duration = .seconds(4)

        public init() {}
    }

    private enum RampLimit { case rising, falling }

    private let gains: Gains
    private var integral = 0.0
    private var rampLimit: RampLimit?
    /// The demand after ramping, always 0...1.
    public private(set) var demand = 0.0

    public init(gains: Gains = Gains()) {
        self.gains = gains
    }

    /// Starts from an existing cooling level, so that taking over never lowers it.
    public mutating func start(atDemand initial: Double, error: Double) {
        demand = min(max(initial, 0), 1)
        integral = min(max(demand - gains.proportional * error, 0), 1)
        rampLimit = nil
    }

    /// Advances the controller. Returns the new demand.
    ///
    /// - Parameter mayFall: false keeps the demand from dropping for now, without storing up the drop.
    public mutating func update(
        error: Double,
        elapsed: Duration,
        ceiling: Double = 1,
        riseFactor: Double = 1,
        mayFall: Bool = true
    ) -> Double {
        guard error.isFinite else { return demand }
        let step = min(max(elapsed, .zero), gains.maximumStep).inSeconds
        let proportional = gains.proportional * error

        // Anti-windup: stop integrating in a direction the output cannot follow, whether that is
        // because it is saturated or because the ramp has not caught up yet.
        let unlimited = proportional + integral
        let blockedHigh = unlimited >= ceiling || rampLimit == .rising
        let blockedLow = unlimited <= 0 || rampLimit == .falling
        if !(error > 0 && blockedHigh), !(error < 0 && blockedLow) {
            integral = min(max(integral + proportional * step / gains.integralTime.inSeconds, 0), 1)
        }

        let wanted = min(max(proportional + integral, 0), ceiling)
        let highest = demand + gains.risePerSecond * riseFactor * step
        let lowest = mayFall ? demand - gains.fallPerSecond * step : demand
        if wanted > highest {
            demand = highest
            rampLimit = .rising
        } else if wanted < lowest {
            demand = lowest
            rampLimit = .falling
        } else {
            demand = wanted
            rampLimit = nil
        }
        demand = min(max(demand, 0), 1)
        return demand
    }
}
