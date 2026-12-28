import WindletCore

/// The things worth remembering. Contains no user, path or identifier, so it is safe to log.
public enum ServiceEvent: Hashable, Sendable {
    case sessionBegan(target: Double)
    /// Every fan has accepted the change to forced mode. The targets are the ones they get next.
    case tookOver([FanTarget])
    /// Maximum cooling was decided on. Whether the fans get there is another question.
    case protecting(ProtectiveTrigger)
    /// Windlet had the fans and lets go of them. This also ends the session, except for reasons
    /// that keep it.
    case releasing(ReleaseReason)
    case handoffConfirmed(HandoffTiming, attempts: Int)
    /// The attempts are used up, or nothing is left to write. Contested fans had come back and were out
    /// again before that was confirmed. Nobody can say who has them, so Windlet leaves them alone.
    case handoffUnconfirmed(attempts: Int, contested: [FanID])
    /// A session ended while macOS had the fans anyway.
    case sessionEnded(ReleaseReason)
    /// The record a previous instance left behind is from before the last restart of the Mac.
    case staleRecordIgnored
    case recordClearFailed
    /// It still says that Windlet had the fans, but not that it has seen them back.
    case recordUpdateFailed

    public var summary: String {
        switch self {
        case .sessionBegan(let target):
            "Adaptive armed with a target of \(target.degreesText)"
        case .tookOver(let targets):
            "Took over, asking for " + targets.map { "\($0.fan.id) at \($0.rpm.rpmText)" }.joined(separator: ", ")
        case .protecting(let trigger):
            "Asking for maximum cooling because \(trigger.summary)"
        case .releasing(let reason):
            "Returning the fans to macOS. \(reason.summary)"
        case .handoffConfirmed(let timing, let attempts):
            "macOS has the fans, confirmed by reading both (\(timing.toConfirmation.inSeconds.tenthsText) s, \(attempts) attempt\(attempts == 1 ? "" : "s"))"
        case .handoffUnconfirmed(let attempts, let contested):
            "The return to macOS is NOT confirmed after \(attempts) attempt\(attempts == 1 ? "" : "s")"
                + contested.map { ". \($0) had come back and is out again" }.joined()
        case .sessionEnded(let reason):
            "Session ended. \(reason.summary)"
        case .staleRecordIgnored:
            "Found an ownership record from before the last restart of this Mac and removed it"
        case .recordClearFailed:
            "The ownership record could not be removed"
        case .recordUpdateFailed:
            "The ownership record could not be updated"
        }
    }

    /// More about this event, for people who measure. The summary is for everyone else.
    public var details: String? {
        guard case .handoffConfirmed(let timing, _) = self else { return nil }
        func milliseconds(_ duration: Duration) -> String { "\(Int((duration.inSeconds * 1000).rounded())) ms" }
        let first = timing.toFirstAttempt.map { "first write after \(milliseconds($0))" } ?? "nothing written"
        return first + ", all automatic after \(milliseconds(timing.toAllAutomatic))"
            + ", confirmed after \(milliseconds(timing.toConfirmation))"
    }
}

/// How long the steps of one return took, counted from the event that caused it.
///
/// For a restarted service that event is its own start. How long launchd took to start it is not in
/// here, because the new process cannot know when the old one died.
public struct HandoffTiming: Hashable, Sendable {
    /// Until the first write. Nil if macOS had the fans already, so that none was needed.
    public var toFirstAttempt: Duration?
    /// Until the first of the two looks that found every fan in automatic mode.
    public var toAllAutomatic: Duration
    /// Until the second one.
    public var toConfirmation: Duration

    public init(toFirstAttempt: Duration?, toAllAutomatic: Duration, toConfirmation: Duration) {
        self.toFirstAttempt = toFirstAttempt
        self.toAllAutomatic = toAllAutomatic
        self.toConfirmation = toConfirmation
    }
}
