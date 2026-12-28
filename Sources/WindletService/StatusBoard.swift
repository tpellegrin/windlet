import os
import WindletCore

/// The latest report, readable at any time without waiting for the control loop.
///
/// Clients keep getting answers while the loop is blocked, and the answers say so.
public final class StatusBoard: Sendable {
    private struct Entry {
        var report: StatusReport
        var takenAt: MonotonicInstant?
        var publishedAt: MonotonicInstant
        var request: ControlService.PendingRequest?
        var hasNothingToWaitFor = true
    }

    /// Older than this, the last known state is no longer presented as the current one.
    static let staleAfter: Duration = .seconds(10)

    private let entry: OSAllocatedUnfairLock<Entry>
    private let clock: any MonotonicClock

    init(initial: StatusReport, clock: any MonotonicClock) {
        self.clock = clock
        entry = OSAllocatedUnfairLock(initialState: Entry(report: initial, takenAt: nil, publishedAt: clock.now()))
    }

    func publish(
        _ report: StatusReport,
        takenAt: MonotonicInstant?,
        request: ControlService.PendingRequest?,
        hasNothingToWaitFor: Bool
    ) {
        let now = clock.now()
        entry.withLock {
            $0 = Entry(
                report: report, takenAt: takenAt, publishedAt: now, request: request,
                hasNothingToWaitFor: hasNothingToWaitFor
            )
        }
    }

    /// See `ControlService.hasNothingToWaitFor`. As of the last report.
    var hasNothingToWaitFor: Bool { entry.withLock { $0.hasNothingToWaitFor } }

    /// The answer to a status request. The app also learns about a request waiting for it, and what it
    /// needs to start or renew a session.
    public func reply(to peer: Peer) -> ServiceReply {
        var report = report()
        guard peer.role == .app else {
            report.epoch = nil
            return .status(report, request: nil)
        }
        let pending = entry.withLock { $0.request }
        let isForPeer = pending?.requester.user == peer.user && pending?.outcome == .waiting
        return .status(report, request: isForPeer ? pending?.request : nil)
    }

    public func report() -> StatusReport {
        let current = entry.withLock { $0 }
        let now = clock.now()
        var report = current.report
        report.ageInSeconds = current.takenAt.map { max(0, now.since($0).inSeconds) }
        let silence = now.since(current.publishedAt)
        for index in report.transitions.indices { report.transitions[index].secondsAgo += silence.inSeconds }
        if let remaining = report.session?.secondsRemaining {
            report.session?.secondsRemaining = max(0, (remaining - silence.inSeconds).rounded())
        }
        if silence > Self.staleAfter {
            report.phase = .unavailable
            report.authority = .unknown
            report.message = StatusReport.Message(
                code: "not-responding",
                text: "The fan service has not reported for \(Int(silence.inSeconds)) seconds."
            )
        }
        return report
    }
}

/// Proof that the control loop is moving, readable from another thread.
///
/// The control loop runs on its own queue and does blocking I/O, so nothing on that queue could
/// notice that it is stuck. A supervisor on a separate thread watches this instead.
public final class Heartbeat: Sendable {
    /// A healthy cycle takes milliseconds and starts at least every two seconds.
    public static let limit: Duration = .seconds(8)

    private let lastBeat: OSAllocatedUnfairLock<MonotonicInstant>
    private let clock: any MonotonicClock

    /// - Parameter clock: should not count time asleep, or every wake would look like a stall.
    public init(clock: any MonotonicClock) {
        self.clock = clock
        lastBeat = OSAllocatedUnfairLock(initialState: clock.now())
    }

    func beat() {
        let now = clock.now()
        lastBeat.withLock { $0 = now }
    }

    /// Time since the last sign of life, if that is longer than a healthy loop would ever take.
    public func stall() -> Duration? {
        let silence = clock.now().since(lastBeat.withLock { $0 })
        return silence > Self.limit ? silence : nil
    }
}
