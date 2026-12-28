import Foundation
import os
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// The production loop, with a clock that moves only when a test says so.
///
/// Between two cycles the loop really pauses, as it does in windletd. Whatever happens during a pause
/// has to end it, or it would wait for up to two seconds.
private final class LoopRig: Sendable {
    let mac = SimulatedMac()
    let service: ControlService
    let app: LocalServiceClient
    let peer = Peer(role: .app, user: SimulatedMac.user)
    private let time: ManualTime
    private let loop: ServiceLoop
    private let events = OSAllocatedUnfairLock(initialState: [ServiceEvent]())
    private let running: Task<Void, Never>

    init(
        change: (inout ControlService.Configuration) -> Void = { _ in },
        onEvent: @escaping @Sendable (ServiceEvent, SimulatedMac) -> Void = { _, _ in }
    ) async {
        let time = ManualTime(mac: mac)
        self.time = time
        // The lease is tested elsewhere. Here nobody has to renew.
        var configuration = ControlService.Configuration(
            source: .simulation, host: SimulatedMac.host, bootSession: SimulatedMac.bootSession, standingBlockers: []
        )
        configuration.lease = .seconds(24 * 3600)
        change(&configuration)
        service = mac.makeService(configuration: configuration) { [events, mac] event in
            events.withLock { $0.append(event) }
            onEvent(event, mac)
        }
        app = LocalServiceClient(service: service, peer: peer)
        let loop = ServiceLoop(service: service) { try await time.pause($0) }
        self.loop = loop
        running = Task { await loop.run() }
        await app.connect()
        await settle()
    }

    deinit { running.cancel() }

    /// How many pauses have begun so far, which is how many cycles have run.
    var cycles: Int { time.pauses }
    var report: StatusReport { service.board.report() }

    /// Waits until the loop has nothing to do before its next pause ends.
    func settle() async {
        while !(loop.isPausing && time.isAwaited) { try? await Task.sleep(for: .microseconds(200)) }
    }

    /// Lets time pass, cycle by cycle. Returns early once the condition holds.
    @discardableResult
    func run(for duration: Duration, until condition: (StatusReport) -> Bool = { _ in false }) async -> Bool {
        let end = mac.elapsed + duration
        while true {
            await settle()
            if condition(report) { return true }
            guard mac.elapsed < end else { return false }
            time.advance(atMost: end - mac.elapsed)
        }
    }

    /// Windlet has both fans, they respond, and the loop is back at its ordinary pace.
    func takeOver() async throws {
        mac.setTemperatures(cpu: 80, gpu: 60)
        guard case .status(let report, _) = try await app.send(.status),
              case .began = try await app.send(.begin(BeginSession(policy: .target(70), epoch: report.epoch)))
        else { throw Rejection.malformed }
        #expect(await run(for: .seconds(60)) { $0.phase == .active })
        await run(for: .seconds(10))
        #expect(mac.modes == [1, 1])
    }

    /// Moves on to the end of the current pause, which is when the next cycle begins.
    func endPause() { time.advance(atMost: .seconds(2)) }

    /// Stops the given time after a cycle, in the middle of the pause that follows it.
    func pause(after offset: Duration) async {
        await settle()
        let before = cycles
        endPause()
        await run(for: offset)
        #expect(cycles == before + 1, "in the pause after the next cycle")
    }

    var timing: HandoffTiming? {
        events.withLock { events in
            events.reversed().lazy.compactMap { if case .handoffConfirmed(let timing, _) = $0 { timing } else { nil } }.first
        }
    }
}

/// Pauses that end when the simulated Mac's clock says so.
private final class ManualTime: Sendable {
    private struct Sleeper {
        let until: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var sleepers: [Int: Sleeper] = [:]
        var count = 0
    }

    private let mac: SimulatedMac
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(mac: SimulatedMac) { self.mac = mac }

    var pauses: Int { state.withLock { $0.count } }
    var isAwaited: Bool { state.withLock { !$0.sleepers.isEmpty } }

    func pause(_ duration: Duration) async throws {
        let id = state.withLock { state in
            state.count += 1
            return state.count
        }
        let until = mac.elapsed + duration
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.sleepers[id] = Sleeper(until: until, continuation: continuation) }
                // Cancelled before it was in the list.
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func cancel(_ id: Int) {
        state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
    }

    /// Moves time on to the end of the next pause, but not further than `limit`.
    func advance(atMost limit: Duration) {
        let next = state.withLock { $0.sleepers.values.map(\.until).min() } ?? mac.elapsed + limit
        mac.advance(by: min(limit, max(next - mac.elapsed, .zero)))
        let now = mac.elapsed
        let due = state.withLock { state in
            let due = state.sleepers.filter { $0.value.until <= now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values
        }
        due.forEach { $0.continuation.resume() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SchedulingTests {
    /// Right after a cycle, in between, and right before the next one.
    static let offsets: [Double] = [0.01, 0.1, 0.5, 1, 1.4, 1.9, 1.99]

    enum Interruption: CaseIterable, Sendable {
        case command, lostConnection, sleep, stop
    }

    /// The one second from docs/safety.md, on the loop that windletd really runs.
    @Test(arguments: Interruption.allCases, offsets)
    func theReturnDoesNotWaitForTheNextCycle(interruption: Interruption, offset: Double) async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        await rig.pause(after: .seconds(offset))
        let writes = rig.mac.writes.count
        let start = rig.mac.elapsed
        switch interruption {
        case .command: _ = try await rig.app.send(.release(quitting: false))
        case .lostConnection: await rig.app.disconnect()
        case .sleep: await rig.service.prepareForSleep()
        case .stop: await rig.service.stop()
        }
        #expect(rig.mac.macOSHasFans, "written at once")
        #expect(rig.mac.onlyReturnedFans(after: writes))
        #expect(await rig.run(for: .seconds(5)) { $0.authority == .macOS })
        let total = (rig.mac.elapsed - start).inSeconds
        #expect(total <= 1, "\(total) s, \(offset) s after a cycle")

        let timing = try #require(rig.timing)
        #expect(try #require(timing.toFirstAttempt) <= .milliseconds(50))
        #expect(timing.toAllAutomatic <= .milliseconds(100))
        #expect(timing.toConfirmation - timing.toAllAutomatic >= .seconds(0.5), "two looks, half a second apart")
        #expect(timing.toConfirmation <= .seconds(1))
    }

    /// A limit that lies between two cycles is kept to the moment, not to the next cycle.
    @Test func aLimitBetweenTwoCyclesEndsThePause() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        await rig.pause(after: .seconds(1))
        let session = try #require(await rig.service.session)
        let end = rig.mac.elapsed + .seconds(60)
        _ = try await rig.app.send(.update(session: session.id, policy: .target(70), timeLimit: .set(60)))
        #expect(await rig.run(for: .seconds(70)) { $0.authority == .macOS })
        #expect((0.5...0.7).contains((rig.mac.elapsed - end).inSeconds), "\((rig.mac.elapsed - end).inSeconds)")
    }

    /// The loop is back at its ordinary pace when a fan cannot be reached any more. The next looks do
    /// not wait for that pace, and neither does the return.
    @Test(arguments: [0, 1])
    func aMissedTargetSpeedsUpTheLoop(fan: Int) async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        rig.mac.configure { $0.looksBeforeTarget[fan] = SimulatedMac.Looks(then: .failure) }
        #expect(await rig.run(for: .seconds(10)) { $0.authority == .macOS })
        let looks = rig.mac.falseLooks.map(\.at)
        #expect(looks.count == 3)
        for (look, planned) in zip(looks, [0, 0.5, 1]) {
            #expect(abs((look - looks[0]).inSeconds - planned) < 0.05)
        }
        let letGo = try #require(rig.mac.writes.first { $0.kind == .returnToAutomatic }).startedAt
        #expect((letGo - looks[0]).inSeconds <= 1.05)
        #expect((rig.mac.elapsed - looks[0]).inSeconds <= 1.6)
    }

    /// A call to the hardware hangs for three seconds while a fan waits for its target. By then the
    /// wait is over, so nothing is sent any more.
    @Test func aStuckReadingDoesNotStretchTheWait() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        rig.mac.configure { $0.looksBeforeTarget[1] = SimulatedMac.Looks([.failure]) }
        #expect(await rig.run(for: .seconds(10)) { _ in !rig.mac.falseLooks.isEmpty })
        let writes = rig.mac.writes.count
        let calls = rig.mac.blockedCalls
        let unblock = rig.mac.blockCalls()
        rig.endPause()
        while rig.mac.blockedCalls == calls { try await Task.sleep(for: .microseconds(200)) }
        rig.mac.advance(by: .seconds(3))
        unblock()
        await rig.settle()
        #expect(rig.mac.onlyReturnedFans(after: writes))
        #expect(rig.mac.macOSHasFans)
        #expect(await rig.run(for: .seconds(5)) { $0.authority == .macOS })
    }

    /// A return that fails is tried again on its own schedule and reported after the last attempt.
    @Test func aReturnThatFailsKeepsItsPace() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        await rig.pause(after: .seconds(0.1))
        rig.mac.configure { $0.ignoresReturnOf = [1] }
        let before = rig.mac.writes.count
        let start = rig.mac.elapsed
        _ = try await rig.app.send(.release(quitting: false))
        #expect(await rig.run(for: .seconds(15)) { $0.authority == .unconfirmed })
        let attempts = rig.mac.writes.dropFirst(before).filter { $0.fan == 1 }.map { ($0.startedAt - start).inSeconds }
        #expect(attempts.count == 5)
        for (attempt, planned) in zip(attempts, [0, 0.5, 1.5, 3.5, 7.5]) {
            #expect(abs(attempt - planned) < 0.1, "\(attempts)")
        }
    }

    @Test func anIdleLoopKeepsItsPace() async throws {
        let rig = await LoopRig()
        await rig.run(for: .seconds(4))
        let before = rig.cycles
        await rig.run(for: .seconds(60))
        #expect((29...30).contains(rig.cycles - before))
    }

    /// Clients ask often, and none of that makes anything due sooner.
    @Test func messagesDoNotSpeedUpTheLoop() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        let session = try #require(await rig.service.session)
        let epoch = await rig.service.epoch
        let before = rig.cycles
        for sequence in 1...300 {
            await rig.run(for: .milliseconds(100))
            _ = try await rig.app.send(.status)
            _ = try await rig.app.send(.renew(session: session.id, sequence: UInt64(sequence), epoch: epoch))
        }
        #expect((14...16).contains(rig.cycles - before), "\(rig.cycles - before) cycles in 30 seconds")
    }

    /// Every hardware call is slow, and someone chooses System in the middle of a reading. The rest of
    /// that reading must not stand in the way.
    @Test func aReadingMakesWayForTheReturn() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        // 21 calls make a reading, so the next one would take 0.8 seconds.
        let latency = Duration.milliseconds(40)
        rig.mac.configure { $0.latency = latency }
        let calls = rig.mac.blockedCalls
        let unblock = rig.mac.blockCalls()
        rig.endPause()
        while rig.mac.blockedCalls == calls { try await Task.sleep(for: .microseconds(200)) }

        let start = rig.mac.elapsed
        let writes = rig.mac.writes.count
        let service = rig.service
        let peer = rig.peer
        let payload = try #require(ServiceProtocol.encode(ServiceRequest(.release(quitting: false))))
        let stop = Task { await service.handle(payload, from: peer) }
        while service.line.isEmpty { try await Task.sleep(for: .microseconds(200)) }
        unblock()
        guard case .status(let report, _) = await stop.value else {
            Issue.record("expected the return to be accepted")
            return
        }
        #expect(report.authority == .returning)
        let first = try #require(rig.mac.writes.dropFirst(writes).first)
        #expect(first.kind == .returnToAutomatic)
        #expect(first.startedAt - start <= latency * 3, "\((first.startedAt - start).inSeconds) s")
        #expect(await rig.run(for: .seconds(5)) { $0.authority == .macOS })
        // The confirmation was published right away. The full reading that follows it takes much longer.
        #expect(try #require(rig.timing).toConfirmation <= .seconds(1))
    }

    /// The full reading after a return may take a while. Until it is there the two looks are the newest
    /// anyone knows, and nobody may be told that some other app has the fans.
    @Test func theAnswerDoesNotWaitForTheNextReading() async throws {
        let unblock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let rig = await LoopRig(onEvent: { event, mac in
            if case .handoffConfirmed = event { unblock.withLock { $0 = mac.blockCalls() } }
        })
        try await rig.takeOver()
        await rig.pause(after: .seconds(1))
        _ = try await rig.app.send(.release(quitting: false))
        await rig.settle()
        let calls = rig.mac.blockedCalls
        rig.endPause()
        while rig.mac.blockedCalls == calls { try await Task.sleep(for: .microseconds(200)) }

        #expect(rig.report.phase == .system)
        #expect(rig.report.authority == .macOS)
        #expect(rig.report.fans.map(\.mode) == ["automatic", "automatic"])
        unblock.withLock { $0 }?()
        await rig.settle()
    }

    /// Someone who keeps asking cannot keep the service from reading the sensors.
    @Test func aCrowdCannotStarveTheReadings() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        let service = rig.service
        let peer = rig.peer
        let payload = try #require(ServiceProtocol.encode(
            ServiceRequest(.renew(session: UUID(), sequence: 1, epoch: nil))
        ))
        let crowd = (0..<8).map { _ in
            Task { while !Task.isCancelled { _ = await service.handle(payload, from: peer) } }
        }
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        #expect(await rig.run(for: .seconds(5)) { $0.phase == .protecting }, "the heat is noticed all the same")
        crowd.forEach { $0.cancel() }
        for task in crowd { await task.value }
        #expect(rig.mac.targets == [5348, 5776])
    }

    /// Whoever asked is gone before the answer arrives. The return goes on without them.
    @Test func aReturnDoesNotNeedItsClient() async throws {
        let rig = await LoopRig()
        try await rig.takeOver()
        await rig.pause(after: .seconds(0.3))
        let start = rig.mac.elapsed
        let app = rig.app
        let request = Task { try await app.send(.release(quitting: true)) }
        request.cancel()
        await rig.app.disconnect()
        #expect(await rig.run(for: .seconds(5)) { $0.authority == .macOS })
        #expect((rig.mac.elapsed - start).inSeconds <= 1)
    }

    /// The Mac slept for an hour in the middle of a pause. The service looks at everything right away.
    @Test func aWakeEndsThePause() async throws {
        let rig = await LoopRig()
        await rig.pause(after: .seconds(0.1))
        await rig.service.prepareForSleep()
        await rig.settle()
        rig.mac.sleep(for: .seconds(3600))
        let cycles = rig.cycles
        await rig.service.didWake()
        #expect(rig.report.authority == .unknown, "nothing from before the sleep is passed off as current")
        #expect(await rig.run(for: .seconds(0.2)) { $0.authority == .macOS })
        #expect(rig.cycles > cycles)
    }
}
