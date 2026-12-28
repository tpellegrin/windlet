import Foundation
import os
import WindletCore
import WindletService

/// Runs the production service on a simulated Mac, with a simulated app that holds the session.
///
/// Simulated time only moves here, between control cycles, so runs are exact and repeatable. A cycle
/// runs when the service says that it is due, and at no other time, as `ServiceLoop` does it. A
/// command that forgets to ask for the next cycle therefore takes as long here as it really would.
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
    /// What the app read in its last report, which its messages have to quote.
    private var knownEpoch: UInt64?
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
        service = mac.makeService(
            supervisedLimit: supervisedLimit, tuning: tuning, log: Self.record(mac, in: eventLog)
        )
    }

    private static func record(
        _ mac: SimulatedMac, in log: OSAllocatedUnfairLock<[(at: Duration, event: ServiceEvent)]>
    ) -> @Sendable (ServiceEvent) -> Void {
        { event in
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
        readEpoch()
    }

    private func readEpoch() {
        if case .status(let report, _) = service.board.reply(to: app) { knownEpoch = report.epoch }
    }

    @discardableResult
    public func begin(_ policy: AdaptivePolicy, timeLimit: Double? = nil) async throws -> SessionGrant {
        readEpoch()
        let request = BeginSession(
            policy: policy, timeLimit: timeLimit, isSupervised: supervisedLimit != nil, epoch: knownEpoch
        )
        switch await service.handle(ServiceRequest(.begin(request)), from: app) {
        case .began(let grant, _):
            keep(grant)
            return grant
        case .rejected(let rejection):
            throw rejection
        default:
            throw Rejection.malformed
        }
    }

    /// The app looks after this session from now on.
    public func keep(_ grant: SessionGrant) {
        self.grant = grant
        sequence = 0
        nextRenewal = mac.elapsed + .seconds(2)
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
    ///
    /// - Parameters:
    ///   - bootSession: what macOS tells the new instance. Nil if it does not say.
    ///   - canWrite: false if the new instance has no right to change anything.
    public func restartService(bootSession: String? = SimulatedMac.bootSession, canWrite: Bool = true) async {
        service = mac.makeService(
            supervisedLimit: supervisedLimit, canWrite: canWrite, records: mac, bootSession: bootSession,
            tuning: tuning, log: Self.record(mac, in: eventLog)
        )
        await service.start()
        await launchApp()
    }

    /// Lets the Mac sleep the way the real service does: return the fans first, then sleep.
    public func sleep(for duration: Duration) async {
        await fallAsleep()
        mac.sleep(for: duration)
        await wake()
    }

    /// macOS announces sleep and waits up to ten seconds for the fans.
    public func fallAsleep() async {
        await service.prepareForSleep()
        let limit = mac.elapsed + .seconds(10)
        while await !service.hasNothingToWaitFor, mac.elapsed < limit {
            await passTime(until: limit)
            await handleWhatIsDue()
        }
    }

    /// macOS says that the Mac is awake again. The app, if it still works, reports back a second later.
    public func wake() async {
        await service.didWake()
        nextRenewal = mac.elapsed + .seconds(1)
    }

    /// Lets simulated time pass. Stops early once `condition` holds, and says whether it did.
    @discardableResult
    public func run(for duration: Duration, until condition: (@Sendable (StatusReport) -> Bool)? = nil) async -> Bool {
        let end = mac.elapsed + duration
        while true {
            await handleWhatIsDue()
            if let condition, condition(service.board.report()) { return true }
            guard mac.elapsed < end else { return false }
            await passTime(until: end)
        }
    }

    /// A sign of life from the app and the next cycle of the service, if it is time for them.
    private func handleWhatIsDue() async {
        await renewIfDue()
        let now = mac.clock.now()
        guard await service.dueAt.map({ now >= $0 }) ?? true else { return }
        await service.tick()
        let count = eventLog.withLock { $0.count }
        timeline.append(Moment(at: elapsed, report: service.board.report(), eventCount: count))
    }

    /// Moves time on to whatever comes next.
    private func passTime(until end: Duration) async {
        var next = min(end, await service.dueAt?.offset ?? end)
        if grant != nil, isAppHealthy { next = min(next, nextRenewal) }
        // A cycle takes time, too. If the next one is due by now, it follows without a pause.
        if next > mac.elapsed { mac.advance(by: next - mac.elapsed) }
    }

    private func renewIfDue() async {
        guard isAppHealthy, let grant, mac.elapsed >= nextRenewal else { return }
        nextRenewal = mac.elapsed + .seconds(2)
        var reply = await renew(grant)
        if reply == .rejected(.superseded) {
            // The Mac woke up since. The app looks at the report and tries again, like the real one.
            readEpoch()
            reply = await renew(grant)
        }
        switch reply {
        case .rejected(.superseded): break
        case .rejected: self.grant = nil
        default: break
        }
    }

    private func renew(_ grant: SessionGrant) async -> ServiceReply {
        sequence += 1
        return await send(.renew(session: grant.id, sequence: sequence, epoch: knownEpoch))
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
        for case (_, .handoffConfirmed(let timing, _)) in events {
            confirmedReturns += 1
            longestReturnSeconds = max(longestReturnSeconds, timing.toConfirmation.inSeconds)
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
