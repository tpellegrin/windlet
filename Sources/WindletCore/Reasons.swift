/// Why both fans are at maximum regardless of the target, the ramp or the quiet setting.
public enum ProtectiveTrigger: Hashable, Sendable {
    case thermalPressure(ThermalPressure)
    case extremeTemperature(GroupReading)

    public var summary: String {
        switch self {
        case .thermalPressure(let pressure):
            "macOS reports \(pressure.rawValue) thermal pressure"
        case .extremeTemperature(let reading):
            "the \(reading.group.title) reached \(reading.celsius.degreesText)"
        }
    }
}

/// Why the fans go back to macOS.
public enum ReleaseReason: Hashable, Sendable {
    // Ordinary operation: the session stays armed and may take over again later.
    case cooledDown
    case onBattery
    case systemSleep

    // Somebody ended the session.
    case requested
    case ownerQuit
    case ownerDisconnected
    case leaseExpired
    case timeLimit
    case userSwitched
    case serviceStopping

    // Something is wrong. The session ends and nothing takes over again without a new request.
    case telemetry(TelemetryProblem)
    case fan(FanID, FanFault)
    case timeGap
    case controlNotAllowed
    case recordKeepingFailed
    case recoveredAfterRestart

    /// Ordinary releases keep the session; everything else needs a new, explicit request.
    public var keepsSession: Bool {
        switch self {
        case .cooledDown, .onBattery, .systemSleep: true
        default: false
        }
    }

    public var isFault: Bool {
        switch self {
        case .telemetry, .fan, .timeGap, .controlNotAllowed, .recordKeepingFailed, .recoveredAfterRestart: true
        default: false
        }
    }

    public var code: String {
        switch self {
        case .cooledDown: "cooled-down"
        case .onBattery: "on-battery"
        case .systemSleep: "system-sleep"
        case .requested: "requested"
        case .ownerQuit: "owner-quit"
        case .ownerDisconnected: "owner-disconnected"
        case .leaseExpired: "lease-expired"
        case .timeLimit: "time-limit"
        case .userSwitched: "user-switched"
        case .serviceStopping: "service-stopping"
        case .telemetry: "telemetry"
        case .fan(_, .controlReclaimed): "control-reclaimed"
        case .fan: "fan-fault"
        case .timeGap: "time-gap"
        case .controlNotAllowed: "control-not-allowed"
        case .recordKeepingFailed: "record-keeping-failed"
        case .recoveredAfterRestart: "recovered-after-restart"
        }
    }

    public var summary: String {
        switch self {
        case .cooledDown: "The Mac cooled down."
        case .onBattery: "Adaptive pauses on battery power."
        case .systemSleep: "The Mac is going to sleep."
        case .requested: "This was requested."
        case .ownerQuit: "Windlet quit."
        case .ownerDisconnected: "The Windlet app closed unexpectedly."
        case .leaseExpired: "The Windlet app stopped responding."
        case .timeLimit: "The session reached its time limit."
        case .userSwitched: "Another user became active."
        case .serviceStopping: "The fan service is stopping."
        case .telemetry(let problem): problem.summary
        case .fan(let id, let fault): "\(id) \(fault.summary)."
        case .timeGap: "Control was interrupted for too long to continue safely."
        case .controlNotAllowed: "Fan control is no longer allowed on this Mac."
        case .recordKeepingFailed: "Windlet could not record that it took over the fans."
        case .recoveredAfterRestart: "The fan service had to restart."
        }
    }
}

public enum Adjustment: String, Hashable, Codable, Sendable {
    case rising, falling, steady
}

/// Why the engine decided what it decided. While Windlet has the fans, these are intentions. What has
/// come of them is in `FanVerdict`.
public enum DecisionReason: Hashable, Sendable {
    // macOS has the fans.
    case belowTarget(startsAt: Double)
    case waitingForSustainedHeat(remaining: Duration)
    case pausedAfterCooldown(remaining: Duration)
    case onBattery
    case criticalPressure
    case otherController
    case uncertainFanMode(FanID, UInt64)
    case incompleteTelemetry(TelemetryProblem)

    // Windlet has the fans.
    case takingOver
    case regulating(Adjustment)
    case atMaximum
    case coolingDown(remaining: Duration)
    case maximumCooling(ProtectiveTrigger)
    case recheckingTelemetry(TelemetryProblem)
    case recheckingFan(FanID, FanFault)

    case release(ReleaseReason)

    public var code: String {
        switch self {
        case .belowTarget: "below-target"
        case .waitingForSustainedHeat: "waiting-for-sustained-heat"
        case .pausedAfterCooldown: "paused-after-cooldown"
        case .onBattery: "on-battery"
        case .criticalPressure: "critical-pressure"
        case .otherController: "other-controller"
        case .uncertainFanMode: "uncertain-fan-mode"
        case .incompleteTelemetry: "incomplete-telemetry"
        case .takingOver: "taking-over"
        case .regulating(let adjustment): "regulating-\(adjustment.rawValue)"
        case .atMaximum: "at-maximum"
        case .coolingDown: "cooling-down"
        case .maximumCooling: "maximum-cooling"
        case .recheckingTelemetry: "rechecking-telemetry"
        case .recheckingFan: "rechecking-fan"
        case .release(let reason): reason.code
        }
    }

    public var summary: String {
        switch self {
        case .belowTarget(let start):
            "Adaptive starts after sustained heat above \(start.degreesText)."
        case .waitingForSustainedHeat(let remaining):
            "Warm. Adaptive starts in \(remaining.shortText) if it stays that way."
        case .pausedAfterCooldown(let remaining):
            "Just cooled down. Adaptive can start again in \(remaining.shortText)."
        case .onBattery:
            "Adaptive pauses on battery power."
        case .criticalPressure:
            "Thermal pressure is critical. Adaptive waits until it eases."
        case .otherController:
            "Windlet does not compete with other fan control apps."
        case .uncertainFanMode(let id, let value):
            "\(id) reports mode \(value), which Windlet does not know."
        case .incompleteTelemetry(let problem):
            "\(problem.summary) Adaptive waits."
        case .takingOver:
            "Checking that both fans respond."
        case .regulating(.rising):
            "Above target. Raising the fans gradually."
        case .regulating(.falling):
            "Below target. Lowering the fans gradually."
        case .regulating(.steady):
            "Keeping the fan speed as it is."
        case .atMaximum:
            "Asking for the most this mode allows. The target is a preference, not a guarantee."
        case .coolingDown(let remaining):
            "Cool again. macOS gets the fans back in \(remaining.shortText)."
        case .maximumCooling(let trigger):
            "Maximum cooling was requested because \(trigger.summary)."
        case .recheckingTelemetry(let problem):
            "\(problem.summary) Holding the fans while checking again."
        case .recheckingFan(let id, let fault):
            "\(id) \(fault.summary). Checking again."
        case .release(let reason):
            reason.summary
        }
    }
}
