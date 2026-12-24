import Foundation
import os
import WindletClient
import WindletCore
import WindletService

/// Reads the fans without any ability to change them, for as long as that is needed.
protocol Monitoring: Sendable {
    func start()
    func stop()
    /// The latest reading. Says so itself when it is too old to be true.
    func report() -> StatusReport
}

/// Reads this Mac's fans and sensors in this process.
final class DirectMonitor: Monitoring {
    private let service = ReadOnlyMonitor.makeService()
    private let task = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    deinit { stop() }

    func start() {
        let loop = ServiceLoop(service: service)
        task.withLock { task in
            if task == nil { task = Task.detached { await loop.run() } }
        }
    }

    func stop() {
        task.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    func report() -> StatusReport { service.board.report() }
}
