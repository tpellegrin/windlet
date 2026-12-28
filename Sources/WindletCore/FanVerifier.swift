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
    /// The fan is in forced mode, but a target meant for it was never sent, because its mode could not
    /// be established right before. Carries the last failure to read it, if that was the reason.
    ///
    /// `isFirst` is true if the fan has had no target at all since the takeover.
    case targetNotDelivered(isFirst: Bool, HardwareFailure?)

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
        case .targetNotDelivered(let isFirst, let failure):
            let cause = failure.map { ", because its mode could not be read (\($0.summary))" } ?? " in time"
            return "did not get its \(isFirst ? "first" : "new") speed\(cause)"
        }
    }
}

public enum FanVerdict: Hashable, Sendable {
    /// A speed was decided on, and the fan has not accepted it yet.
    case pending
    /// The fan has accepted its target. The latest reading has not found it there yet, and a healthy
    /// fan may need that long.
    case settling
    /// Mode, target and measured speed all agree with what the fan has accepted last.
    case verified
    /// Something disagrees, but not yet for long enough to rule out a glitch.
    case suspect(FanFault)
    case failed(FanFault)

    var isSuspect: Bool {
        if case .suspect = self { return true }
        return false
    }
}

/// The targets one fan has accepted since Windlet took it over. What was only decided on, or got lost
/// on the way, is not in here.
public struct AcceptedTargets: Hashable, Sendable {
    /// The latest one, or nil before the first.
    public private(set) var rpm: Double?
    /// Which way the last change went. Taking over counts as a rise, because it never slows a fan down.
    public private(set) var direction = Adjustment.rising
    /// When a target was last higher than the one before it. The first one and a repeated one are not.
    public private(set) var raisedAt: MonotonicInstant?

    public init() {}

    public mutating func add(_ rpm: Double, at now: MonotonicInstant) {
        if let previous = self.rpm, rpm != previous {
            direction = rpm > previous ? .rising : .falling
            if direction == .rising { raisedAt = now }
        }
        self.rpm = rpm
    }
}

/// Checks one fan's mode, target and measured speed, separately, against what it was asked to do.
///
/// Speed is compared with the range of targets in force during the settling window rather than with
/// the latest target alone. A fan that follows a ramp with some lag stays inside that range. A fan
/// that is stuck falls out of it, even though the target keeps moving.
///
/// It also keeps account of a target that was decided on and could not be sent. Only an accepted
/// target settles that account. New decisions, good readings and the other fan do not.
public struct FanVerifier: Sendable {
    public struct Tolerances: Sendable {
        /// Targets are stored as 32-bit floats, so a readback should match almost exactly.
        public var targetRPM = 5.0
        /// Steady fans on the reference Mac stayed within 37 RPM of their target.
        public var speedRPM = 200.0
        public var speedFraction = 0.10
        /// A change of about 3,300 RPM was seen to take 4 to 5 seconds on the reference Mac.
        public var settle: Duration = .seconds(10)
        /// The longest a fan in forced mode may wait for a target, whatever the reason. A fan may take
        /// 1.5 seconds to report forced mode, and this leaves it one more look after that. Looks that
        /// keep failing end it earlier: after three of them, spread over at least one second.
        public var delivery: Duration = .seconds(2)

        public init() {}
    }

    private struct Command: Sendable {
        let at: MonotonicInstant
        let rpm: Double
    }

    /// A target that was decided on and has not reached the fan.
    private struct Debt: Sendable {
        let since: MonotonicInstant
        var failedLooks = Persistence()
        var isPersistent = false
        var lastFailure: HardwareFailure?
    }

    public let fan: FanDescriptor
    private let tolerances: Tolerances
    /// What the fan ought to do: its speed at the takeover, and every target it has accepted since.
    private var commands: [Command]
    private var debt: Debt?
    private var modeTrouble = Persistence()
    private var targetTrouble = Persistence()
    private var speedTrouble = Persistence()
    /// True once the fan itself has reported forced mode.
    public private(set) var isEngaged = false
    public private(set) var accepted = AcceptedTargets()
    /// The speed decided on last, whether or not the fan has accepted it.
    public private(set) var requestedRPM: Double?
    /// What is known right now. A new target takes back what was verified for the one before.
    public private(set) var verdict = FanVerdict.pending

    /// Every fan is owed a target from the moment it may be in forced mode.
    ///
    /// - Parameter initialRPM: the measured speed at takeover, which starts the settling window.
    public init(fan: FanDescriptor, initialRPM: Double, at now: MonotonicInstant, tolerances: Tolerances = Tolerances()) {
        self.fan = fan
        self.tolerances = tolerances
        commands = [Command(at: now, rpm: initialRPM)]
        debt = Debt(since: now)
    }

    // MARK: - Sending a target

    public mutating func willCommand(_ rpm: Double) {
        requestedRPM = rpm
    }

    /// The fan has reported forced mode and accepted the target right after it. That is all it says:
    /// whether the fan keeps the target and turns accordingly is up to the next reading.
    public mutating func didCommand(_ rpm: Double, at now: MonotonicInstant) {
        requestedRPM = rpm
        accepted.add(rpm, at: now)
        commands.append(Command(at: now, rpm: rpm))
        isEngaged = true
        debt = nil
        if !verdict.isSuspect { verdict = .settling }
    }

    /// The look right before a target did not find forced mode, so the target was not sent. Returns why
    /// the fan has to go back, or nil while there is time for another look.
    public mutating func didNotCommand(
        after look: Result<FanMode, HardwareFailure>, at now: MonotonicInstant
    ) -> FanFault? {
        var open = debt ?? Debt(since: now)
        switch look {
        case .success(.unrecognized(let value)):
            return .modeUnrecognized(value)
        case .success:
            // One look is enough. If it is real, writing again would be fighting the owner. Before the
            // fan has ever reported forced mode it is merely slow, and `evaluate` counts that.
            if isEngaged { return .controlReclaimed }
        case .failure(let failure):
            open.lastFailure = failure
            open.isPersistent = open.failedLooks.note(at: now)
        }
        debt = open
        if !verdict.isSuspect { verdict = .pending }
        return overdueTarget(at: now)
    }

    /// True while a target that was decided on has not reached the fan.
    public var isOwedTarget: Bool { debt != nil }

    /// When the fan has to go back, unless it has accepted a target by then.
    public var targetDeadline: MonotonicInstant? { debt.map { $0.since + tolerances.delivery } }

    /// Why the fan has to go back, once it has waited too long for a target. Nothing but an accepted
    /// target stops this clock, so it has to be asked even when no new target is due.
    public func overdueTarget(at now: MonotonicInstant) -> FanFault? {
        guard let debt, debt.isPersistent || now.since(debt.since) >= tolerances.delivery else { return nil }
        if debt.lastFailure == nil, !isEngaged { return .modeNotAccepted }
        return .targetNotDelivered(isFirst: accepted.rpm == nil, debt.lastFailure)
    }

    // MARK: - Reading it back

    /// The fan was missing from the latest reading, so nothing verified earlier can be claimed now.
    public mutating func didNotRead() {
        if verdict == .verified { verdict = .settling }
    }

    @discardableResult
    public mutating func evaluate(_ state: FanState, now: MonotonicInstant) -> FanVerdict {
        verdict = judge(state, now: now)
        return verdict
    }

    private mutating func judge(_ state: FanState, now: MonotonicInstant) -> FanVerdict {
        switch state.mode {
        case .unrecognized(let value):
            return .failed(.modeUnrecognized(value))
        case .automatic, .system:
            // One reading is enough. If it is real, writing again would be fighting the owner.
            if isEngaged { return .failed(.controlReclaimed) }
            return modeTrouble.note(at: now) ? .failed(.modeNotAccepted) : .suspect(.modeNotAccepted)
        case .forced:
            isEngaged = true
            modeTrouble.clear()
        }

        guard let target = accepted.rpm else { return .pending }
        if abs(state.targetRPM - target) > tolerances.targetRPM {
            let fault = FanFault.targetNotKept(asked: target, reported: state.targetRPM)
            return targetTrouble.note(at: now) ? .failed(fault) : .suspect(fault)
        }
        targetTrouble.clear()

        let expected = expectedRange(now: now)
        if state.actualRPM < expected.lowerBound || state.actualRPM > expected.upperBound {
            let fault = FanFault.speedMismatch(expected: expected, measured: state.actualRPM)
            return speedTrouble.note(at: now) ? .failed(fault) : .suspect(fault)
        }
        speedTrouble.clear()

        // The old target is still fine. That says nothing about the one that did not arrive.
        if isOwedTarget { return .pending }
        return abs(state.actualRPM - target) <= allowance(for: target) ? .verified : .settling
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
