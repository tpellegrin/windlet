import Foundation
import os
import WindletCore
import WindletService

/// Runs the production service on a simulated Mac, with a simulated app that holds the session.
///
/// Simulated time only moves here, between control cycles, so runs are exact and repeatable.
public actor SimulatedSession {
    public struct Moment: Sendable {
        public let at: Duration
        public let report: StatusReport
        /// How many of `events` had happened by then.
        public let eventCount: Int
    }

    public nonisolated let mac: SimulatedMac
    public private(set) var service: ControlService
    public private(set) var app = Peer(role: .app, user: SimulatedMac.user)
    /// Every published state, one per control cycle.
    public private(set) var timeline: [Moment] = []

    private let eventLog = OSAllocatedUnfairLock(initialState: [(at: Duration, event: ServiceEvent)]())
    private let supervisedLimit: Duration?
    private let tuning: AdaptiveTuning
    private var grant: SessionGrant?
    private var sequence: UInt64 = 0
    private var nextRenewal: Duration = .zero
    private var isAppHealthy = true
    private let origin: Duration

    public init(
        seed: UInt64 = 1,
        supervisedLimit: Duration? = nil,
        tuning: AdaptiveTuning = AdaptiveTuning(),
        thermalSpeed: Double = 1
    ) {
        let mac = SimulatedMac(seed: seed, thermalSpeed: thermalSpeed)
        self.mac = mac
        self.supervisedLimit = supervisedLimit
        self.tuning = tuning
        origin = mac.elapsed
        service = Self.makeService(mac, log: eventLog, supervisedLimit: supervisedLimit, tuning: tuning)
    }

    private static func makeService(
        _ mac: SimulatedMac,
        log: OSAllocatedUnfairLock<[(at: Duration, event: ServiceEvent)]>,
        supervisedLimit: Duration?,
        tuning: AdaptiveTuning
    ) -> ControlService {
        mac.makeService(supervisedLimit: supervisedLimit, tuning: tuning) { event in
            let now = mac.elapsed
            log.withLock { $0.append((now, event)) }
        }
    }

    public var report: StatusReport { service.board.report() }
    public var elapsed: Duration { mac.elapsed - origin }
    public var events: [(at: Duration, event: ServiceEvent)] {
        eventLog.withLock { $0 }.map { ($0.at - origin, $0.event) }
    }

    public func start() async {
        await service.start()
        await service.peerConnected(app)
    }

    @discardableResult
    public func begin(_ policy: AdaptivePolicy, timeLimit: Double? = nil) async throws -> SessionGrant {
        let request = BeginSession(policy: policy, timeLimit: timeLimit, isSupervised: supervisedLimit != nil)
        switch await service.handle(ServiceRequest(.begin(request)), from: app) {
        case .began(let grant, _):
            self.grant = grant
            sequence = 0
            nextRenewal = mac.elapsed + .seconds(2)
            return grant
        case .rejected(let rejection):
            throw rejection
        default:
            throw Rejection.malformed
        }
    }

    @discardableResult
    public func send(_ command: ServiceCommand, from peer: Peer? = nil) async -> ServiceReply {
        await service.handle(ServiceRequest(command), from: peer ?? app)
    }

    /// The app hangs: its connection stays open but it stops proving that it is alive.
    public func hangApp() { isAppHealthy = false }

    /// The app is gone, and the system closes its connection.
    public func crashApp() async {
        isAppHealthy = false
        await service.peerDisconnected(app)
    }

    /// Someone opens the app again. It starts without a session, as always.
    public func launchApp() async {
        app = Peer(role: .app, user: SimulatedMac.user)
        grant = nil
        isAppHealthy = true
        await service.peerConnected(app)
    }

    /// The service process dies without any cleanup, and launchd starts a new one.
    public func restartService() async {
        service = Self.makeService(mac, log: eventLog, supervisedLimit: supervisedLimit, tuning: tuning)
        await service.start()
        await launchApp()
    }

    /// Lets the Mac sleep the way the real service does: return the fans first, then sleep.
    public func sleep(for duration: Duration) async {
        await service.prepareForSleep()
        for _ in 0..<60 where await !service.isHandedOver {
            mac.advance(by: await service.tick())
        }
        mac.sleep(for: duration)
        await service.didWake()
        nextRenewal = mac.elapsed + .seconds(1)
    }

    /// Lets simulated time pass. Stops early once `condition` holds, and says whether it did.
    @discardableResult
    public func run(for duration: Duration, until condition: (@Sendable (StatusReport) -> Bool)? = nil) async -> Bool {
        let end = mac.elapsed + duration
        while true {
            await renewIfDue()
            let delay = await service.tick()
            let report = service.board.report()
            timeline.append(Moment(at: elapsed, report: report, eventCount: eventLog.withLock { $0.count }))
            if let condition, condition(report) { return true }
            let remaining = end - mac.elapsed
            guard remaining > .zero else { return false }
            var step = min(delay, remaining)
            if grant != nil, isAppHealthy { step = min(step, max(nextRenewal - mac.elapsed, .milliseconds(50))) }
            mac.advance(by: step)
        }
    }

    private func renewIfDue() async {
        guard isAppHealthy, let grant, mac.elapsed >= nextRenewal else { return }
        sequence += 1
        nextRenewal = mac.elapsed + .seconds(2)
        let reply = await service.handle(ServiceRequest(.renew(session: grant.id, sequence: sequence)), from: app)
        if case .rejected = reply { self.grant = nil }
    }
}

/// Numbers that describe one simulated run.
public struct SimulationMetrics: Codable, Hashable, Sendable {
    public var totalSeconds = 0.0
    /// Time with at least one fan in forced mode.
    public var forcedSeconds = 0.0
    public var takeovers = 0
    public var confirmedReturns = 0
    public var longestReturnSeconds = 0.0
    /// Target writes to the first fan, not counting those at takeover.
    public var speedChanges = 0
    /// How often the first fan's target changed direction while Windlet held it.
    public var reversals = 0
    public var hottestCelsius = 0.0
    public var writes = 0

    public init(_ session: SimulatedSession) async {
        let mac = session.mac
        let events = await session.events
        let timeline = await session.timeline
        totalSeconds = await session.elapsed.inSeconds
        forcedSeconds = mac.forcedTime.inSeconds
        for case (_, .tookOver) in events { takeovers += 1 }
        for case (_, .handoffConfirmed(let duration, _)) in events {
            confirmedReturns += 1
            longestReturnSeconds = max(longestReturnSeconds, duration.inSeconds)
        }
        hottestCelsius = timeline.compactMap { $0.report.hottest?.celsius }.max() ?? 0
        writes = mac.writes.count

        var previous: Double?
        var direction = 0.0
        for write in mac.writes where write.fan == 0 {
            guard case .target(let rpm) = write.kind else {
                previous = nil
                direction = 0
                continue
            }
            if let previous {
                speedChanges += 1
                let step = rpm - previous
                if step * direction < 0 { reversals += 1 }
                if step != 0 { direction = step }
            }
            previous = rpm
        }
    }
}
