import Foundation
import WindletCore

/// Watches the control loop from a thread of its own.
///
/// A hardware call that never returns blocks the control queue, and with it every timer and every
/// command handled there. The only safe way out is to end the process: that closes the connection
/// to the hardware, and the next instance finds the ownership record and returns the fans.
public final class Supervisor: Sendable {
    /// Starts watching. The thread ends after reporting one stall.
    ///
    /// - Parameter onStall: runs on the supervising thread and must not touch the control service.
    public init(
        heartbeat: Heartbeat,
        checkEvery interval: TimeInterval = 1,
        onStall: @escaping @Sendable (Duration) -> Void
    ) {
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: interval)
                if let silence = heartbeat.stall() { return onStall(silence) }
            }
        }
        thread.name = "windlet.supervisor"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
