/// Something wrong with one fan while Windlet controls it.
public enum FanFault: Hashable, Sendable {
    /// The write was accepted but the fan never reported forced mode.
    case modeNotAccepted
    /// The fan was under Windlet's control and went back to automatic without being asked.
    case controlReclaimed
    case modeUnrecognized(UInt64)
    /// The fan reports a different target from the one written.
    case targetNotKept(asked: Double, reported: Double)
    /// The target is right but the fan does not turn accordingly.
    case speedMismatch(expected: ClosedRange<Double>, measured: Double)
    case writeFailed(HardwareFailure)

    public var summary: String {
        switch self {
        case .modeNotAccepted:
            return "did not accept the change to manual control"
        case .controlReclaimed:
            return "was taken back by macOS, the firmware or another app"
        case .modeUnrecognized(let value):
            return "reported an unknown mode (\(value))"
        case .targetNotKept(let asked, let reported):
            return "was asked for \(asked.rpmText) but reports a target of \(reported.rpmText)"
        case .speedMismatch(let expected, let measured):
            return "should turn at \(expected.lowerBound.rpmText) or more but measures \(measured.rpmText)"
        case .writeFailed(let failure):
            return "rejected a command: \(failure.summary)"
        }
    }
}

public enum FanVerdict: Hashable, Sendable {
    /// Within the time a healthy fan needs to respond.
    case settling
    /// Mode, target and measured speed all agree with what was asked.
    case verified
    /// Something disagrees, but not yet for long enough to rule out a glitch.
    case suspect(FanFault)
    case failed(FanFault)
}

/// Checks one fan's mode, target and measured speed, separately, against what it was asked to do.
///
/// Speed is compared with the range of targets in force during the settling window rather than with
/// the latest target alone. A fan that follows a ramp with some lag stays inside that range. A fan
/// that is stuck falls out of it, even though the target keeps moving.
public struct FanVerifier: Sendable {
    public struct Tolerances: Sendable {
        /// Targets are stored as 32-bit floats, so a readback should match almost exactly.
        public var targetRPM = 5.0
        /// Steady fans on the reference Mac stayed within 37 RPM of their target.
        public var speedRPM = 200.0
        public var speedFraction = 0.10
        /// A change of about 3,300 RPM was seen to take 4 to 5 seconds on the reference Mac.
        public var settle: Duration = .seconds(10)

        public init() {}
    }

    private struct Command: Sendable {
        let at: MonotonicInstant
        let rpm: Double
    }

    public let fan: FanDescriptor
    private let tolerances: Tolerances
    private let startedAt: MonotonicInstant
    private var commands: [Command]
    private var modeTrouble = Persistence()
    private var targetTrouble = Persistence()
    private var speedTrouble = Persistence()
    /// True once the fan itself has reported forced mode.
    public private(set) var isEngaged = false
    /// The last target written, or nil before the first one.
    public private(set) var commandedRPM: Double?

    /// - Parameter initialRPM: the measured speed at takeover, which starts the settling window.
    public init(fan: FanDescriptor, initialRPM: Double, at now: MonotonicInstant, tolerances: Tolerances = Tolerances()) {
        self.fan = fan
        self.tolerances = tolerances
        startedAt = now
        commands = [Command(at: now, rpm: initialRPM)]
    }

    public mutating func didCommand(_ rpm: Double, at now: MonotonicInstant) {
        commandedRPM = rpm
        commands.append(Command(at: now, rpm: rpm))
    }

    public mutating func evaluate(_ state: FanState, now: MonotonicInstant) -> FanVerdict {
        switch state.mode {
        case .unrecognized(let value):
            return .failed(.modeUnrecognized(value))
        case .automatic where isEngaged:
            // One reading is enough. If it is real, writing again would be fighting the owner.
            return .failed(.controlReclaimed)
        case .automatic:
            return modeTrouble.note(at: now) ? .failed(.modeNotAccepted) : .suspect(.modeNotAccepted)
        case .forced:
            isEngaged = true
            modeTrouble.clear()
        }

        guard let commandedRPM else { return .settling }
        if abs(state.targetRPM - commandedRPM) > tolerances.targetRPM {
            let fault = FanFault.targetNotKept(asked: commandedRPM, reported: state.targetRPM)
            return targetTrouble.note(at: now) ? .failed(fault) : .suspect(fault)
        }
        targetTrouble.clear()

        let expected = expectedRange(now: now)
        if state.actualRPM < expected.lowerBound || state.actualRPM > expected.upperBound {
            let fault = FanFault.speedMismatch(expected: expected, measured: state.actualRPM)
            return speedTrouble.note(at: now) ? .failed(fault) : .suspect(fault)
        }
        speedTrouble.clear()

        let hasArrived = abs(state.actualRPM - commandedRPM) <= allowance(for: commandedRPM)
        return hasArrived || now.since(startedAt) >= tolerances.settle ? .verified : .settling
    }

    private func allowance(for rpm: Double) -> Double {
        max(tolerances.speedRPM, rpm * tolerances.speedFraction)
    }

    private mutating func expectedRange(now: MonotonicInstant) -> ClosedRange<Double> {
        // Keep the command that was in force when the window opened, and everything after it.
        while commands.count > 1, now.since(commands[1].at) >= tolerances.settle {
            commands.removeFirst()
        }
        let lowest = commands.map(\.rpm).min() ?? 0
        let highest = commands.map(\.rpm).max() ?? 0
        return max(0, lowest - allowance(for: lowest))...(highest + allowance(for: highest))
    }
}
