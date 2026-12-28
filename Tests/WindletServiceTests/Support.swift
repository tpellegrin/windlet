import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

extension AdaptivePolicy {
    static func target(_ celsius: Double, style: ResponseStyle = .balanced, runsOnBattery: Bool = false) -> AdaptivePolicy {
        try! AdaptivePolicy(targetCelsius: celsius, style: style, runsOnBattery: runsOnBattery)
    }
}

extension SimulatedSession {
    /// A session that has taken over at `cpu`/`gpu` and proven that both fans respond.
    static func inControl(
        cpu: Double = 80,
        gpu: Double = 60,
        style: ResponseStyle = .balanced,
        seed: UInt64 = 1
    ) async throws -> SimulatedSession {
        let session = SimulatedSession(seed: seed)
        await session.start()
        try await session.begin(.target(70, style: style))
        session.mac.setTemperatures(cpu: cpu, gpu: gpu)
        let isInControl = await session.run(for: .seconds(60)) { $0.phase == .active || $0.phase == .protecting }
        try #require(isInControl)
        await session.run(for: .seconds(12))
        try #require(await session.report.authority == .windlet)
        try #require(await session.report.fans.allSatisfy { $0.check == "verified" })
        return session
    }

    /// Runs until the fans themselves confirm that macOS has them. Returns the simulated seconds it took.
    func secondsUntilSystem(limit: Double = 60) async -> Double? {
        let start = elapsed
        let isDone = await run(for: .seconds(limit)) { $0.authority == .macOS }
        return isDone ? (elapsed - start).inSeconds : nil
    }

    /// Stops right after the next control cycle.
    func runToNextCycle() async {
        guard let due = await service.dueAt?.offset else { return }
        await run(for: due - mac.elapsed)
    }

    /// What an app reads in its report and has to quote to start or renew a session.
    var epoch: UInt64? {
        get async {
            guard case .status(let report, _) = await send(.status) else { return nil }
            return report.epoch
        }
    }

    var releaseReasons: [ReleaseReason] {
        events.compactMap { if case .releasing(let reason) = $0.event { reason } else { nil } }
    }

    var takeoverCount: Int {
        events.filter { if case .tookOver = $0.event { true } else { false } }.count
    }
}

extension SimulatedMac {
    func targetWrites(fan: Int? = nil) -> [Double] {
        writes.compactMap { write in
            guard case .target(let rpm) = write.kind, fan == nil || write.fan == fan else { return nil }
            return rpm
        }
    }

    /// Checks that nothing but returning the fans happened after `count` earlier writes.
    func onlyReturnedFans(after count: Int) -> Bool {
        writes.dropFirst(count).allSatisfy { $0.kind == .returnToAutomatic }
    }
}
