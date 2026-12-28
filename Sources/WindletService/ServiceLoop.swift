import os
import WindletCore

/// Runs a control service in real time: one cycle, a pause as long as the service asks for, repeat.
///
/// A command, a lost connection or the news of sleep can make something due sooner than planned. The
/// service then rings, and the pause ends early. Nothing else shortens it, so an idle service stays
/// at its ordinary pace.
public final class ServiceLoop: Sendable {
    public typealias Pause = @Sendable (Duration) async throws -> Void

    private let service: ControlService
    private let pause: Pause
    private let alarm = Alarm()

    /// - Parameter pause: replaced in tests, which control time themselves.
    public init(service: ControlService, pause: @escaping Pause = { try await Task.sleep(for: $0) }) {
        self.service = service
        self.pause = pause
    }

    /// Starts the next cycle now instead of when it is due. Safe to call from any thread.
    public func wake() {
        alarm.ring()
    }

    /// True while the loop has nothing to do until the pause ends or something rings.
    var isPausing: Bool { alarm.isAwaited }

    /// Runs until the surrounding task is cancelled or `shouldContinue` returns false.
    public func run(while shouldContinue: @Sendable () async -> Bool = { true }) async {
        await service.start()
        await service.callWhenDueSooner { [alarm] in alarm.ring() }
        await withTaskCancellationHandler {
            while !Task.isCancelled, await shouldContinue() {
                let delay = await service.tick()
                let timer = Task { [alarm, pause] in
                    try await pause(delay)
                    try Task.checkCancellation()
                    alarm.ring()
                }
                await alarm.wait()
                timer.cancel()
            }
        } onCancel: {
            alarm.ring()
        }
    }

    /// Returns the fans before the Mac sleeps. Comes back once the return is confirmed or nothing more
    /// can be done for it, and after `limit` in any case: macOS does not wait forever, and a stuck
    /// hardware call might.
    public func prepareForSleep(atMost limit: Duration) async {
        let hasBegun = OSAllocatedUnfairLock(initialState: false)
        Task { [service] in
            await service.prepareForSleep()
            hasBegun.withLock { $0 = true }
        }
        let start = service.clock.now()
        while !(hasBegun.withLock { $0 } && service.board.hasNothingToWaitFor), service.clock.now().since(start) < limit {
            try? await pause(.milliseconds(50))
        }
    }
}

/// Something to wait for that can ring at any time, from any thread.
final class Alarm: Sendable {
    private struct State {
        var isRinging = false
        var sleeper: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Ends the current wait, or the next one if nobody is waiting right now.
    func ring() {
        let sleeper = state.withLock { state in
            defer { state.sleeper = nil }
            if state.sleeper == nil { state.isRinging = true }
            return state.sleeper
        }
        sleeper?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let hasRung = state.withLock { state in
                defer { state.isRinging = false }
                if !state.isRinging { state.sleeper = continuation }
                return state.isRinging
            }
            if hasRung { continuation.resume() }
        }
    }

    var isAwaited: Bool { state.withLock { $0.sleeper != nil } }
}

/// Counts who is waiting to be heard by the control service, so that a slow reading can make way.
final class WaitingLine: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    func enter() { count.withLock { $0 += 1 } }
    func leave() { count.withLock { $0 -= 1 } }
    var isEmpty: Bool { count.withLock { $0 == 0 } }
}
