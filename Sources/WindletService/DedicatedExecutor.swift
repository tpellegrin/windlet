import Dispatch

/// Runs an actor on its own dispatch queue.
///
/// Hardware calls block. On the shared cooperative pool, a stuck call would take a thread away
/// from everything else in the process, including the code that answers clients.
final class DedicatedExecutor: SerialExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(_ job: UnownedJob) {
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}
