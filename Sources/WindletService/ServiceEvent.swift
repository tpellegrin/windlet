import WindletCore

/// The things worth remembering. Contains no user, path or identifier, so it is safe to log.
public enum ServiceEvent: Hashable, Sendable {
    case sessionBegan(target: Double)
    case tookOver([FanTarget])
    case protecting(ProtectiveTrigger)
    /// Windlet had the fans and lets go of them. This also ends the session, except for reasons
    /// that keep it.
    case releasing(ReleaseReason)
    case handoffConfirmed(after: Duration, attempts: Int)
    /// Every fan came back, and at least one was forced again before the second look. Windlet lets
    /// go of it; the report shows another controller.
    case fansTakenAfterReturn
    case handoffUnconfirmed(attempts: Int)
    /// A session ended while macOS had the fans anyway.
    case sessionEnded(ReleaseReason)
    case recordClearFailed

    public var summary: String {
        switch self {
        case .sessionBegan(let target):
            "Adaptive armed with a target of \(target.degreesText)"
        case .tookOver(let targets):
            "Took over: " + targets.map { "\($0.fan.id) at \($0.rpm.rpmText)" }.joined(separator: ", ")
        case .protecting(let trigger):
            "Maximum cooling because \(trigger.summary)"
        case .releasing(let reason):
            "Returning the fans to macOS. \(reason.summary)"
        case .handoffConfirmed(let time, let attempts):
            "macOS has the fans, confirmed by reading both (\(time.inSeconds.tenthsText) s, \(attempts) attempt\(attempts == 1 ? "" : "s"))"
        case .fansTakenAfterReturn:
            "Windlet returned the fans, and another app took them right away"
        case .handoffUnconfirmed(let attempts):
            "The return to macOS is NOT confirmed after \(attempts) attempts"
        case .sessionEnded(let reason):
            "Session ended. \(reason.summary)"
        case .recordClearFailed:
            "The ownership record could not be removed"
        }
    }
}
