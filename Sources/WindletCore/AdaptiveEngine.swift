public struct FanTarget: Hashable, Sendable {
    public let fan: FanDescriptor
    public let rpm: Double

    public init(fan: FanDescriptor, rpm: Double) {
        self.fan = fan
        self.rpm = rpm
    }
}

/// One fan under Windlet's control, as the service sees it.
public struct ControlledFan: Hashable, Sendable {
    public var descriptor: FanDescriptor
    /// What has really been sent to it. The engine has no other memory of its own decisions.
    public var accepted: AcceptedTargets
    /// The last target it should have got did not reach it.
    public var isOwedTarget: Bool
    public var verdict: FanVerdict

    public init(descriptor: FanDescriptor, accepted: AcceptedTargets, isOwedTarget: Bool, verdict: FanVerdict) {
        self.descriptor = descriptor
        self.accepted = accepted
        self.isOwedTarget = isOwedTarget
        self.verdict = verdict
    }
}

public enum FanOwnership: Hashable, Sendable {
    case system
    case windlet([ControlledFan])
}

/// Everything a decision may depend on. Nothing else can influence it.
public struct DecisionInput: Sendable {
    public var now: MonotonicInstant
    public var telemetry: TelemetryAssessment
    public var ownership: FanOwnership
    public var policy: AdaptivePolicy
    public var pressure: ThermalPressure
    public var power: PowerSource
    /// The model's own "as hot as normal use gets" reading.
    public var extremeCelsius: Double

    public init(
        now: MonotonicInstant,
        telemetry: TelemetryAssessment,
        ownership: FanOwnership,
        policy: AdaptivePolicy,
        pressure: ThermalPressure = .nominal,
        power: PowerSource = .adapter,
        extremeCelsius: Double
    ) {
        self.now = now
        self.telemetry = telemetry
        self.ownership = ownership
        self.policy = policy
        self.pressure = pressure
        self.power = power
        self.extremeCelsius = extremeCelsius
    }
}

public struct Decision: Hashable, Sendable {
    public enum Action: Hashable, Sendable {
        /// macOS has the fans and keeps them.
        case leaveWithSystem
        case takeOver([FanTarget])
        /// Windlet has the fans and changes nothing.
        case hold
        case setTargets([FanTarget])
        case release(ReleaseReason)
    }

    public var action: Action
    public var reason: DecisionReason
    /// Cooling demand, 0...1, while Windlet has the fans.
    public var demand: Double?
    /// The temperature target actually steering the fans. Nil while macOS has them and during
    /// protective cooling, when no target applies.
    public var effectiveTarget: Double?
    /// Asks for the next sample sooner than usual.
    public var recheckSoon = false

    public init(
        action: Action,
        reason: DecisionReason,
        demand: Double? = nil,
        effectiveTarget: Double? = nil,
        recheckSoon: Bool = false
    ) {
        self.action = action
        self.reason = reason
        self.demand = demand
        self.effectiveTarget = effectiveTarget
        self.recheckSoon = recheckSoon
    }
}

public struct AdaptiveTuning: Sendable {
    public var gains = DemandController.Gains()
    /// Changes smaller than this are not worth a write. Protective cooling ignores it.
    public var deadbandRPM = 50.0
    /// Changing direction takes more, so sensor noise does not make the fans hunt audibly.
    public var reversalDeadbandRPM = 300.0
    /// The fans keep their speed for this long after a rise. Short bursts then cost one change
    /// instead of a rise and a fall each.
    public var holdAfterRise: Duration = .seconds(20)

    /// Take over once the filtered temperature has been at least this far above target for this
    /// long, without a break.
    public var entryMargin = 3.0
    public var entryDwell: Duration = .seconds(20)
    public var extremeEntryDwell: Duration = .seconds(4)

    /// Hand back after this long below target minus margin with the fans at their minimum.
    public var exitMargin = 4.0
    public var exitDwell: Duration = .seconds(60)
    /// Hand back anyway once the minimum speed has been enough for this long.
    public var minimumSpeedDwell: Duration = .seconds(300)
    public var reentryPause: Duration = .seconds(60)
    /// Taking over again within this window doubles the next exit dwell, up to `maximumBackoff`.
    public var reentryWindow: Duration = .seconds(600)
    public var maximumBackoff = 8.0

    /// This far above target counts as extreme even below the model's own extreme reading.
    public var extremeMargin = 15.0
    public var protectiveHysteresis = 5.0
    public var protectiveHold: Duration = .seconds(10)

    public var quietCeiling = 0.6
    public var quietRiseFactor = 0.5

    /// Rising temperatures count sooner than falling ones.
    public var filterRise: Duration = .seconds(2)
    public var filterFall: Duration = .seconds(6)

    /// A longer pause between decisions means the controller state is stale.
    public var maximumGap: Duration = .seconds(10)

    public init() {}
}

/// Decides, once per sample, who should have the fans and how fast they should turn.
///
/// The order of the checks is the safety policy: loss of trust releases, danger goes to maximum,
/// uncertainty holds, and only then does comfort get a say.
public struct AdaptiveEngine: Sendable {
    private struct Protection: Sendable {
        var trigger: ProtectiveTrigger
        var clearSince: MonotonicInstant?
    }

    private let tuning: AdaptiveTuning
    private var controller: DemandController
    /// The hottest reading with short spikes smoothed out. The ordinary wait looks at this.
    private(set) var filtered: Double?
    private var lastDecision: MonotonicInstant?
    private var lastPolicy: AdaptivePolicy?
    private var lastPower: PowerSource?
    private var telemetryTrouble = Persistence()
    private var protection: Protection?

    /// Since when the filtered temperature has been at or above the starting point, without a break.
    private var hotSince: MonotonicInstant?
    /// Since when it has been hot, or in danger, without falling below the target. Only the short wait
    /// of an emergency counts from here, so a dip on the way there does not delay protection.
    private var warmSince: MonotonicInstant?
    private var coolSince: MonotonicInstant?
    private var idleSince: MonotonicInstant?
    private var cooledDownAt: MonotonicInstant?
    private var backoff = 1.0
    /// How hard macOS was already cooling when Windlet took over. The quiet limit never undercuts it.
    private var demandAtTakeover = 0.0

    public init(tuning: AdaptiveTuning = AdaptiveTuning()) {
        self.tuning = tuning
        controller = DemandController(gains: tuning.gains)
    }

    /// The most demand Quiet uses in ordinary operation, as a share of each fan's range. Higher than
    /// usual if macOS was already cooling harder when Windlet took over.
    public var quietCeiling: Double { max(tuning.quietCeiling, demandAtTakeover) }

    /// Forgets everything learned from past samples, for example after wake.
    public mutating func reset() {
        self = AdaptiveEngine(tuning: tuning)
    }

    public mutating func decide(_ input: DecisionInput) -> Decision {
        let elapsed = lastDecision.map { input.now.since($0) } ?? .zero
        lastDecision = input.now
        let hasGap = elapsed > tuning.maximumGap || elapsed < .zero
        if hasGap { forgetTrends() }

        let decision: Decision
        switch input.ownership {
        case .system:
            decision = decideStandby(input, elapsed: hasGap ? .zero : elapsed)
        case .windlet(let fans):
            decision = hasGap
                ? release(.timeGap)
                : decideControl(input, fans: fans, elapsed: elapsed)
        }
        lastPolicy = input.policy
        lastPower = input.power

        if case .release(let reason) = decision.action {
            forgetTrends()
            if reason == .cooledDown { cooledDownAt = input.now }
        }
        return decision
    }

    // MARK: - macOS has the fans

    private mutating func decideStandby(_ input: DecisionInput, elapsed: Duration) -> Decision {
        protection = nil
        telemetryTrouble.clear()

        func stay(_ reason: DecisionReason) -> Decision {
            Decision(action: .leaveWithSystem, reason: reason)
        }

        if let problem = input.telemetry.problems.first {
            forgetTrends()
            return stay(.incompleteTelemetry(problem))
        }
        guard let hottest = input.telemetry.hottest else {
            forgetTrends()
            return stay(.incompleteTelemetry(.unknownSensors))
        }
        for fan in input.telemetry.fans where !fan.mode.belongsToMacOS {
            forgetTrends()
            guard case .unrecognized(let value) = fan.mode else { return stay(.otherController) }
            return stay(.uncertainFanMode(fan.id, value))
        }
        guard input.policy.runsOnBattery || input.power == .adapter else {
            forgetTrends()
            return stay(.onBattery)
        }

        let temperature = updateFilter(hottest.celsius, elapsed: elapsed)
        // Taking over is a multi-step operation. It is not started in the middle of an emergency
        // that macOS is already handling.
        guard input.pressure < .critical else {
            hotSince = nil
            warmSince = nil
            return stay(.criticalPressure)
        }

        let start = input.policy.targetCelsius + tuning.entryMargin
        let trigger = protectiveTrigger(input, hottest: hottest)
        let isHot = temperature >= start
        // One look below the starting point begins the ordinary wait anew.
        hotSince = isHot ? hotSince ?? input.now : nil
        if isHot || trigger != nil {
            warmSince = warmSince ?? input.now
        } else if temperature < input.policy.targetCelsius {
            warmSince = nil
        }
        guard let since = trigger == nil ? hotSince : warmSince else {
            return stay(.belowTarget(startsAt: start))
        }

        if trigger == nil, let cooledDownAt {
            let remaining = tuning.reentryPause - input.now.since(cooledDownAt)
            if remaining > .zero { return stay(.pausedAfterCooldown(remaining: remaining)) }
        }
        let dwell = trigger == nil ? tuning.entryDwell : tuning.extremeEntryDwell
        let remaining = dwell - input.now.since(since)
        if remaining > .zero { return stay(.waitingForSustainedHeat(remaining: remaining)) }

        return takeOver(input, temperature: temperature, trigger: trigger)
    }

    private mutating func takeOver(
        _ input: DecisionInput,
        temperature: Double,
        trigger: ProtectiveTrigger?
    ) -> Decision {
        let returnedSoon = cooledDownAt.map { input.now.since($0) < tuning.reentryWindow } ?? false
        backoff = returnedSoon ? min(backoff * 2, tuning.maximumBackoff) : 1
        hotSince = nil
        warmSince = nil
        coolSince = nil
        idleSince = nil

        // Start from the cooling macOS already provides, so that taking over can only add to it.
        let existing = input.telemetry.fans
            .map { $0.limits.demand(forRPM: max($0.actualRPM, $0.targetRPM)) }
            .max() ?? 0
        demandAtTakeover = existing
        protection = trigger.map { Protection(trigger: $0) }
        controller.start(
            atDemand: trigger == nil ? existing : 1,
            error: temperature - input.policy.targetCelsius
        )
        let targets = input.telemetry.fans.map { fan in
            FanTarget(
                fan: FanDescriptor(id: fan.id, limits: fan.limits),
                rpm: fan.limits.rpm(forDemand: controller.demand)
            )
        }
        return Decision(
            action: .takeOver(targets),
            reason: trigger.map(DecisionReason.maximumCooling) ?? .takingOver,
            demand: controller.demand,
            effectiveTarget: trigger == nil ? input.policy.targetCelsius : nil
        )
    }

    // MARK: - Windlet has the fans

    private mutating func decideControl(_ input: DecisionInput, fans: [ControlledFan], elapsed: Duration) -> Decision {
        // 1. Anything that breaks trust in the fans or the readings ends control.
        for fan in fans {
            if case .failed(let fault) = fan.verdict { return release(.fan(fan.descriptor.id, fault)) }
        }
        let problem = input.telemetry.problems.first
        if let blocking = input.telemetry.problems.first(where: \.needsNoRecheck) {
            return release(.telemetry(blocking))
        }
        if let problem {
            if telemetryTrouble.note(at: input.now) { return release(.telemetry(problem)) }
        } else {
            telemetryTrouble.clear()
        }

        guard input.policy.runsOnBattery || input.power == .adapter else { return release(.onBattery) }

        // 2. Danger overrides the target, the ramp, the deadband and the quiet setting.
        if let trigger = updateProtection(input) {
            let error = input.telemetry.hottest.map { $0.celsius - input.policy.targetCelsius } ?? 0
            controller.start(atDemand: 1, error: error)
            coolSince = nil
            idleSince = nil
            let targets = targets(for: fans, states: input.telemetry.fans, demand: 1, isProtective: true)
            return Decision(
                action: targets.isEmpty ? .hold : .setTargets(targets),
                reason: .maximumCooling(trigger),
                demand: 1,
                recheckSoon: problem != nil || fans.contains(where: \.verdict.isSuspect)
            )
        }

        // 3. While in doubt, keep the fans where they are. Never read a gap as cooling.
        if let problem { return hold(input, .recheckingTelemetry(problem)) }
        for fan in fans {
            if case .suspect(let fault) = fan.verdict { return hold(input, .recheckingFan(fan.descriptor.id, fault)) }
        }
        guard let hottest = input.telemetry.hottest else { return release(.telemetry(.unknownSensors)) }

        // 4. Comfort.
        return regulate(input, fans: fans, hottest: hottest, elapsed: elapsed)
    }

    private mutating func regulate(
        _ input: DecisionInput,
        fans: [ControlledFan],
        hottest: GroupReading,
        elapsed: Duration
    ) -> Decision {
        let temperature = updateFilter(hottest.celsius, elapsed: elapsed)
        let target = input.policy.targetCelsius
        let error = temperature - target
        let isQuiet = input.policy.style == .quiet
        let ceiling = isQuiet ? quietCeiling : 1

        if lastPolicy != input.policy || lastPower != input.power {
            controller.start(atDemand: controller.demand, error: error)
            coolSince = nil
            idleSince = nil
        }
        let previous = controller.demand
        // Counts from the last rise that has reached a fan.
        let lastRise = fans.compactMap(\.accepted.raisedAt).max()
        let demand = controller.update(
            error: error,
            elapsed: elapsed,
            ceiling: ceiling,
            riseFactor: isQuiet ? tuning.quietRiseFactor : 1,
            mayFall: lastRise.map { input.now.since($0) >= tuning.holdAfterRise } ?? true
        )

        if let remaining = remainingUntilHandback(temperature: temperature, target: target, demand: demand, now: input.now) {
            if remaining <= .zero { return release(.cooledDown) }
            let targets = targets(for: fans, states: input.telemetry.fans, demand: demand)
            return Decision(
                action: targets.isEmpty ? .hold : .setTargets(targets),
                reason: .coolingDown(remaining: remaining),
                demand: demand,
                effectiveTarget: target
            )
        }

        let targets = targets(for: fans, states: input.telemetry.fans, demand: demand)
        let reason: DecisionReason
        if demand >= ceiling, error > 0 {
            reason = .atMaximum
        } else if targets.isEmpty || demand == previous {
            reason = .regulating(.steady)
        } else {
            reason = .regulating(demand > previous ? .rising : .falling)
        }
        return Decision(
            action: targets.isEmpty ? .hold : .setTargets(targets),
            reason: reason,
            demand: demand,
            effectiveTarget: target
        )
    }

    /// Nil while the fans are still needed.
    private mutating func remainingUntilHandback(
        temperature: Double,
        target: Double,
        demand: Double,
        now: MonotonicInstant
    ) -> Duration? {
        let atMinimum = demand <= 0.02
        if atMinimum, temperature <= target - tuning.exitMargin {
            coolSince = coolSince ?? now
        } else if !atMinimum || temperature > target - tuning.exitMargin + 1 {
            coolSince = nil
        }
        if atMinimum, temperature <= target {
            idleSince = idleSince ?? now
        } else {
            idleSince = nil
        }

        let untilCool = coolSince.map { tuning.exitDwell * backoff - now.since($0) }
        let untilIdle = idleSince.map { tuning.minimumSpeedDwell * backoff - now.since($0) }
        if let untilCool { return min(untilCool, untilIdle ?? untilCool) }
        // Merely sitting at minimum speed is not announced as cooling down until it is over.
        if let untilIdle, untilIdle <= .zero { return untilIdle }
        return nil
    }

    // MARK: - Shared pieces

    private func protectiveTrigger(_ input: DecisionInput, hottest: GroupReading?) -> ProtectiveTrigger? {
        if input.pressure >= .serious { return .thermalPressure(input.pressure) }
        if input.telemetry.isComplete, let hottest, hottest.celsius >= extremeThreshold(input) {
            return .extremeTemperature(hottest)
        }
        return nil
    }

    private func extremeThreshold(_ input: DecisionInput) -> Double {
        min(input.policy.targetCelsius + tuning.extremeMargin, input.extremeCelsius)
    }

    /// Protection starts on one sample and ends only after the cause has been gone for a while.
    private mutating func updateProtection(_ input: DecisionInput) -> ProtectiveTrigger? {
        let hottest = input.telemetry.hottest
        if let trigger = protectiveTrigger(input, hottest: hottest) {
            protection = Protection(trigger: trigger)
            return trigger
        }
        guard var current = protection else { return nil }
        let isClear = input.telemetry.isComplete
            && (hottest?.celsius ?? .infinity) < extremeThreshold(input) - tuning.protectiveHysteresis
        current.clearSince = isClear ? current.clearSince ?? input.now : nil
        protection = current
        if let since = current.clearSince, input.now.since(since) >= tuning.protectiveHold {
            protection = nil
            return nil
        }
        return current.trigger
    }

    /// The targets worth sending for this demand, compared with what each fan has really accepted.
    private func targets(
        for fans: [ControlledFan],
        states: [FanState],
        demand: Double,
        isProtective: Bool = false
    ) -> [FanTarget] {
        let isEndOfRange = demand <= 0 || demand >= 1
        var isWorthWriting = false
        let candidates = fans.map { fan -> (target: FanTarget, isOwed: Bool, change: Double) in
            let limits = fan.descriptor.limits
            let rpm = limits.rpm(forDemand: demand)
            guard let accepted = fan.accepted.rpm else {
                // The first target after taking over never lowers the speed the fan already has.
                let state = states.first { $0.id == fan.descriptor.id }
                let current = state.map { limits.clamp(max($0.actualRPM, $0.targetRPM)) } ?? rpm
                return (FanTarget(fan: fan.descriptor, rpm: max(rpm, current)), true, 0)
            }
            let change = abs(rpm - accepted)
            let direction = rpm < accepted ? Adjustment.falling : .rising
            let threshold = isProtective || isEndOfRange
                ? 1
                : direction == fan.accepted.direction ? tuning.deadbandRPM : tuning.reversalDeadbandRPM
            if !fan.isOwedTarget, change >= threshold { isWorthWriting = true }
            return (FanTarget(fan: fan.descriptor, rpm: rpm), fan.isOwedTarget, change)
        }
        // The fans move together, so one adjustment is heard once and not once per fan. A fan that is
        // still owed a target gets the current one in any case. That alone is no reason to touch the other.
        return candidates.filter { $0.isOwed || (isWorthWriting && $0.change >= 1) }.map(\.target)
    }

    private func hold(_ input: DecisionInput, _ reason: DecisionReason) -> Decision {
        Decision(
            action: .hold,
            reason: reason,
            demand: controller.demand,
            effectiveTarget: input.policy.targetCelsius,
            recheckSoon: true
        )
    }

    private func release(_ reason: ReleaseReason) -> Decision {
        Decision(action: .release(reason), reason: .release(reason), recheckSoon: true)
    }

    private mutating func updateFilter(_ celsius: Double, elapsed: Duration) -> Double {
        guard let previous = filtered else {
            filtered = celsius
            return celsius
        }
        let constant = celsius > previous ? tuning.filterRise : tuning.filterFall
        let step = elapsed.inSeconds
        let next = previous + (celsius - previous) * step / (constant.inSeconds + step)
        filtered = next
        return next
    }

    private mutating func forgetTrends() {
        filtered = nil
        hotSince = nil
        warmSince = nil
        coolSince = nil
        idleSince = nil
        protection = nil
        telemetryTrouble.clear()
    }
}
