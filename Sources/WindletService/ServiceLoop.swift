import WindletCore

/// Runs a control service in real time: one cycle, a pause as long as the service asks for, repeat.
public final class ServiceLoop: Sendable {
    private let service: ControlService
    private let alarms: AsyncStream<Void>
    private let ring: AsyncStream<Void>.Continuation

    public init(service: ControlService) {
        self.service = service
        (alarms, ring) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Starts the next cycle now instead of when it is due. Safe to call from any thread.
    public func wake() {
        ring.yield()
    }

    /// Runs until the surrounding task is cancelled or `shouldContinue` returns false.
    public func run(while shouldContinue: @Sendable () async -> Bool = { true }) async {
        await service.start()
        var alarms = alarms.makeAsyncIterator()
        while !Task.isCancelled, await shouldContinue() {
            let delay = await service.tick()
            let timer = Task { [ring] in
                try await Task.sleep(for: delay)
                ring.yield()
            }
            await alarms.next()
            timer.cancel()
        }
    }
}
