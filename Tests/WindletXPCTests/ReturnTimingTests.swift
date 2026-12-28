import Foundation
import os
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation
@testable import WindletXPC

/// How long a return takes with everything windletd uses except the hardware: the production loop in
/// real time, real XPC connections and the real scheduler of this Mac.
///
/// The fans are simulated and answer at once. These times are therefore no promise about real ones.
@Suite(.serialized, .timeLimit(.minutes(1))) struct ReturnTimingTests {
    /// The production loop on a simulated Mac. It runs through the wait for a takeover in no time and
    /// then follows the real clock.
    private final class LiveService: Sendable {
        let mac = SimulatedMac()
        let service: ControlService
        private let events: OSAllocatedUnfairLock<[ServiceEvent]>
        private let state: OSAllocatedUnfairLock<(isFast: Bool, realPauses: Int)>
        private let tasks: [Task<Void, Never>]

        init() {
            let mac = mac
            mac.setConditions { $0.activeUser = getuid() }
            mac.setTemperatures(cpu: 80, gpu: 60)
            var configuration = ControlService.Configuration(
                source: .simulation, host: SimulatedMac.host, bootSession: SimulatedMac.bootSession, standingBlockers: []
            )
            // Hours pass in the fast part, and nobody renews.
            configuration.lease = .seconds(365 * 24 * 3600)
            let events = OSAllocatedUnfairLock(initialState: [ServiceEvent]())
            let state = OSAllocatedUnfairLock(initialState: (isFast: true, realPauses: 0))
            let service = mac.makeService(configuration: configuration) { event in events.withLock { $0.append(event) } }
            let loop = ServiceLoop(service: service) { duration in
                let isFast = state.withLock { state in
                    if !state.isFast { state.realPauses += 1 }
                    return state.isFast
                }
                if isFast { mac.advance(by: duration) } else { try await Task.sleep(for: duration) }
            }
            self.service = service
            self.events = events
            self.state = state
            tasks = [
                Task { await loop.run() },
                Task {
                    let clock = ContinuousClock()
                    var last: ContinuousClock.Instant?
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(1))
                        guard !state.withLock({ $0.isFast }) else { continue }
                        let now = clock.now
                        mac.advance(by: last.map { $0.duration(to: now) } ?? .zero)
                        last = now
                    }
                },
            ]
        }

        func stop() { tasks.forEach { $0.cancel() } }

        /// From here on time passes as it really does. Returns at the beginning of a pause.
        func slowDown() async throws {
            state.withLock { $0.isFast = false }
            try await wait { state.withLock { $0.realPauses } > 0 }
        }

        func wait(until condition: () -> Bool) async throws {
            while !condition() { try await Task.sleep(for: .milliseconds(1)) }
        }

        var timing: HandoffTiming? {
            events.withLock { events in
                events.compactMap { if case .handoffConfirmed(let timing, _) = $0 { timing } else { nil } }.last
            }
        }
    }

    enum Event: CaseIterable, Sendable { case command, lostConnection }

    /// Soon after a cycle is the worst moment: a loop that slept on would need almost two seconds.
    @Test(arguments: Event.allCases)
    func theFansAreBackWithinASecond(event: Event) async throws {
        let live = LiveService()
        defer { live.stop() }
        let (listener, client) = try TestConnection.open(to: live.service)
        defer { listener.invalidate() }
        try await live.wait { live.service.board.report().authority == .macOS }
        guard case .status(let report, _) = try await client.send(.status),
              case .began = try await client.send(.begin(BeginSession(policy: .standard, epoch: report.epoch)))
        else {
            Issue.record("expected a session")
            return
        }
        try await live.wait { live.service.board.report().fans.allSatisfy { $0.check == "verified" } }
        try await live.slowDown()
        try await Task.sleep(for: .milliseconds(100))
        try #require(live.mac.modes == [1, 1], "Windlet has both fans")

        let clock = ContinuousClock()
        let start = clock.now
        switch event {
        case .command:
            guard case .status(let reply, _) = try await client.send(.release(quitting: false)) else {
                Issue.record("expected the return to be accepted")
                return
            }
            #expect(reply.authority == .returning, "accepted is not confirmed")
        case .lostConnection:
            client.disconnect()
        }
        try await live.wait { live.mac.macOSHasFans }
        let written = start.duration(to: clock.now)
        try await live.wait { live.service.board.report().authority == .macOS }
        let confirmed = start.duration(to: clock.now)

        #expect(confirmed <= .seconds(1), "goal under responsive conditions")
        let timing = try #require(live.timing)
        #expect(timing.toConfirmation - timing.toAllAutomatic >= .seconds(0.5))
        func text(_ duration: Duration) -> String { "\((duration.inSeconds * 1000).rounded()) ms" }
        print("Return over XPC after \(event): written \(text(written)), confirmed \(text(confirmed))")
    }
}
