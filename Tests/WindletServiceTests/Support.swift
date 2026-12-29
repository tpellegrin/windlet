import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

extension AdaptivePolicy {
    static func target(_ celsius: Double, style: ResponseStyle = .balanced, runsOnBattery: Bool = false) -> AdaptivePolicy {
        try! AdaptivePolicy(targetCelsius: celsius, style: style, runsOnBattery: runsOnBattery)
    }
}

/// What settles every request from the command line that was made before it.
enum SettlingEvent: CaseIterable, Sendable {
    case stopInTheApp, stopOnTheCommandLine, quit, crashOfTheApp, wake, restartOfTheService, changeOfUser
}

extension SimulatedSession {
    /// Takes two seconds at most, so that no request gets too old because of it.
    func happen(_ event: SettlingEvent) async {
        switch event {
        case .stopInTheApp: await send(.release(quitting: false))
        case .stopOnTheCommandLine:
            await send(.release(quitting: false), from: Peer(role: .commandLine, user: SimulatedMac.user))
        case .quit, .crashOfTheApp:
            if event == .quit { await send(.release(quitting: true)) }
            await crashApp()
            await launchApp()
        case .wake: await sleep(for: .seconds(1))
        case .restartOfTheService: await restartService()
        case .changeOfUser:
            mac.setConditions { $0.activeUser = 502 }
            await run(for: .seconds(2))
            mac.setConditions { $0.activeUser = SimulatedMac.user }
        }
    }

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
        try #require(await session.service.hasVerifiedTakeover)
        // On the way to a new speed a fan is settling, not verified. Nothing is missing or in doubt.
        try #require(await session.report.fans.allSatisfy { ["settling", "verified"].contains($0.check) })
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

    /// When this session began on the clock of the simulated Mac. Its writes and looks use that one.
    var origin: Duration { mac.elapsed - elapsed }

    var releaseReasons: [ReleaseReason] {
        events.compactMap { if case .releasing(let reason) = $0.event { reason } else { nil } }
    }

    var takeoverCount: Int {
        events.filter { if case .tookOver = $0.event { true } else { false } }.count
    }
}

extension SimulatedMac {
    /// What `windlet adaptive` makes of a command that someone gives now, a moment after whatever happened
    /// last. At the very same moment the order would be unknown.
    func request(_ policy: AdaptivePolicy, timeLimit: Double? = nil) -> AdaptiveRequest {
        advance(by: .milliseconds(1))
        return AdaptiveRequest(policy: policy, timeLimit: timeLimit, madeAt: clock.now())
    }

    func targetWrites(fan: Int? = nil) -> [Double] {
        writes.compactMap { write in
            guard case .target(let rpm) = write.kind, fan == nil || write.fan == fan else { return nil }
            return rpm
        }
    }

    /// The last target a fan was sent before `time`, or nil if it has had none since it was taken over.
    func lastTarget(of fan: Int, at time: Duration) -> Double? {
        let last = writes.last { $0.fan == fan && $0.at <= time }
        if case .target(let rpm) = last?.kind { return rpm }
        return nil
    }

    /// Checks that nothing but returning the fans happened after `count` earlier writes.
    func onlyReturnedFans(after count: Int) -> Bool {
        writes.dropFirst(count).allSatisfy { $0.kind == .returnToAutomatic }
    }
}
