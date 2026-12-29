import Foundation
import WindletCore

/// Owns the fans, or knows that it does not.
///
/// Every hardware write in Windlet happens in this actor. No method suspends, so each call runs to
/// completion before the next one starts: a command can never observe or interrupt a half-finished
/// transition. Time passes only between calls, and `tick()` checks everything that time can spoil.
public actor ControlService {
    public struct Configuration: Sendable {
        public var source: StatusReport.Source
        public var host: HostIdentity
        /// Identifies this boot in ownership records. Nil if macOS does not say.
        public var bootSession: String?
        /// Reasons known in advance why this copy may not control fans here.
        public var standingBlockers: [ControlBlocker]
        /// Set by supervised validation builds.
        public var supervisedLimit: Duration?
        /// Whether somebody has to promise to warn about sleep before the fans may be taken over. The
        /// simulation has no sleep of its own and needs nobody.
        public var needsSleepWarnings = false
        public var tuning = AdaptiveTuning()

        public var cycle: Duration = .seconds(2)
        /// Time between two looks when something needs confirming.
        public var recheck: Duration = .seconds(0.5)
        /// How long the fans stay with Windlet after the app last proved it is alive.
        public var lease: Duration = .seconds(10)
        /// A decision older than this may no longer be carried out.
        public var maximumDecisionAge: Duration = .seconds(2)
        /// Waiting time after each failed attempt to return the fans. Its length bounds the attempts.
        public var handoffRetries: [Duration] = [.seconds(0.5), .seconds(1), .seconds(2), .seconds(4)]
        /// Once a handoff is reported as unconfirmed, keep trying at this pace, this many times.
        public var lateRetryInterval: Duration = .seconds(30)
        public var lateRetryLimit = 10
        /// A handoff that is neither confirmed nor refused by then is reported as unconfirmed.
        public var handoffDeadline: Duration = .seconds(15)

        public init(
            source: StatusReport.Source,
            host: HostIdentity,
            bootSession: String?,
            standingBlockers: [ControlBlocker],
            supervisedLimit: Duration? = nil
        ) {
            self.source = source
            self.host = host
            self.bootSession = bootSession
            self.standingBlockers = standingBlockers
            self.supervisedLimit = supervisedLimit
        }
    }

    enum Control {
        /// Windlet has no fans and has nothing left to undo.
        case none
        case holding([FanVerifier])
        case returning(Handoff)
        /// Every attempt was used up without proof that macOS has the fans, or a fan is out that Windlet
        /// must not write to any more.
        case unconfirmed(Handoff)
    }

    struct PendingRequest: Sendable {
        let request: AdaptiveRequest
        let requester: Peer
        var outcome = AdaptiveRequest.Outcome.waiting
    }

    struct Transition {
        let id: Int
        let kind: StatusReport.Transition.Kind
        let reason: StatusReport.Message
        let at: MonotonicInstant
    }

    let configuration: Configuration
    let reader: any FanHardwareReading
    /// Nil in processes that only monitor. Without it nothing in this actor can write.
    let writer: (any FanHardwareWriting)?
    let host: any HostMonitoring
    let records: any OwnershipRecords
    let clock: any MonotonicClock
    let log: @Sendable (ServiceEvent) -> Void

    /// Answers status questions without entering the actor.
    public nonisolated let board: StatusBoard
    public nonisolated let heartbeat: Heartbeat
    nonisolated let line = WaitingLine()
    private nonisolated let executor = DedicatedExecutor(label: "windlet.control")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    var inventory: HardwareInventory?
    /// The inventory still describes this Mac as far as anyone knows, but should be read again.
    var isInventoryStale = false
    private var discoveredAt: MonotonicInstant?
    var discoveryFailure: HardwareFailure?
    var hasLegacyController = false
    var assessor = TelemetryAssessor()
    var telemetry = TelemetryAssessment(takenAt: nil)
    var engine: AdaptiveEngine
    var conditions: HostConditions {
        didSet { if conditions.activeUser != oldValue.activeUser { settleRequests() } }
    }

    var session: Session? {
        // A request from the command line is about the situation it was made in.
        didSet { if session?.id != oldValue?.id { settleRequests() } }
    }
    var control = Control.none
    var hasVerifiedTakeover = false
    /// See `StatusReport.epoch`.
    var epoch = ControlService.newEpoch()
    var hasSleepWarnings: Bool
    /// Why the last attempt to get write access failed. Nil while nothing is known to be wrong.
    var accessFailure: HardwareFailure?
    private var nextAccessCheck: MonotonicInstant?
    var isAsleep = false
    var isStopping = false
    var lastDecision: Decision?
    var lastRelease: (reason: ReleaseReason, isConfirmed: Bool)?
    var transitions: [Transition] = []
    private var transitionCount = ControlService.newTransitionCount()
    var connectedApps: Set<Peer> = []
    /// The latest request from the command line that was passed on, with what came of it.
    var pendingRequest: PendingRequest?
    /// Requests from the command line count only if they were made after this. A new instance does not
    /// know what happened before it, so for its first one that is the moment it was created.
    private(set) var requestsSettledAt: MonotonicInstant
    /// When the newest request that ever got here in time was made.
    var newestRequestMadeAt: MonotonicInstant?

    /// There is no usable reading, so the next one comes soon and is not cut short.
    private var isReadingOwed = false
    private var ringer: (@Sendable () -> Void)?
    /// When the next cycle has to run. Nil before the first one.
    public private(set) var dueAt: MonotonicInstant?

    public init(
        configuration: Configuration,
        reader: any FanHardwareReading,
        writer: (any FanHardwareWriting)?,
        host: any HostMonitoring,
        records: any OwnershipRecords,
        clock: any MonotonicClock,
        awakeClock: any MonotonicClock,
        log: @escaping @Sendable (ServiceEvent) -> Void = { _ in }
    ) {
        self.configuration = configuration
        self.reader = reader
        self.writer = writer
        self.host = host
        self.records = records
        self.clock = clock
        self.log = log
        engine = AdaptiveEngine(tuning: configuration.tuning)
        requestsSettledAt = clock.now()
        conditions = HostConditions(power: .unknown)
        hasSleepWarnings = !configuration.needsSleepWarnings
        heartbeat = Heartbeat(clock: awakeClock)
        board = StatusBoard(
            initial: StatusReport(
                source: configuration.source,
                phase: .unavailable,
                authority: .unknown,
                message: StatusReport.Message(code: "starting", text: "Reading the fans and sensors."),
                host: configuration.host,
                controlBlockers: configuration.standingBlockers.map(StatusReport.Message.init)
            ),
            clock: clock
        )
    }

    // MARK: - Lifecycle

    /// Must run once before anything else. Cleans up after a previous instance that did not get to.
    public func start() {
        conditions = host.conditions()
        refreshWriteAccess()
        recoverPreviousOwnership()
        // The first client should find readings, not an empty report. But fans on their way back
        // to macOS do not wait for that.
        if hasTimeToRead { readTelemetry() }
        publish()
    }

    /// One control cycle. Returns how long to wait before the next one.
    ///
    /// Only for whoever runs the service, normally `ServiceLoop`. An early cycle is harmless, but it
    /// has to go through the loop, which would otherwise not learn when the next one is due.
    @discardableResult
    public func tick() -> Duration {
        heartbeat.beat()
        defer { heartbeat.beat() }

        conditions = host.conditions()
        endSessionIfDue()
        // The way back comes before everything that might take a while.
        continueHandoff()
        releaseFansWithoutTarget()
        if hasTimeToRead, readTelemetry(isInterruptible: !isReadingOwed) {
            releaseFansWithoutTarget()
            switch control {
            case .none: considerTakingOver()
            case .holding(let fans): regulate(fans)
            case .returning, .unconfirmed: break
            }
        }
        // Reading and writing take time, too, and the session may have run out over it.
        endSessionIfDue()
        retryWriteAccessIfDue()
        expirePendingRequest()
        publish()
        return planNextCycle()
    }

    /// A slow reading must not hold up the next step of a return.
    private var hasTimeToRead: Bool {
        guard case .returning(let handoff) = control else { return true }
        return handoff.nextStep.since(clock.now()) >= assessor.maximumReadTime
    }

    /// Whether something will call `prepareForSleep()` in time. Without that there is no takeover.
    public func setSleepWarnings(areAvailable: Bool) {
        hasSleepWarnings = areAvailable || !configuration.needsSleepWarnings
        if !hasSleepWarnings { endSession(.controlNotAllowed) }
        settle()
    }

    /// Returns the fans before sleep. The session stays armed and resumes waiting after wake.
    public nonisolated func prepareForSleep() async {
        await promptly { service in
            service.isAsleep = true
            service.release(.systemSleep)
            service.settle()
        }
    }

    /// Everything known from before sleep is out of date: the readings, which hardware is there, and
    /// whether the app still works.
    public nonisolated func didWake() async {
        await promptly { $0.wake() }
    }

    private func wake() {
        isAsleep = false
        // Normally done long before. If the warning never came, do it now.
        release(.systemSleep)
        isInventoryStale = true
        isReadingOwed = true
        telemetry = TelemetryAssessment(takenAt: nil)
        assessor.reset()
        engine.reset()
        lastDecision = nil
        // The app was asleep as well, so it gets one lease to report back. That alone permits nothing:
        // until a renewal from after this moment arrives, macOS keeps the fans, however hot it gets.
        beginEpoch()
        session?.isOwnerPresent = false
        session?.leaseEndsAt = clock.now() + configuration.lease
        settle()
    }

    /// Ends everything before the process exits. Keep calling `tick()` until `hasNothingToWaitFor`.
    public nonisolated func stop() async {
        await promptly { service in
            service.isStopping = true
            service.beginEpoch()
            service.endSession(.serviceStopping)
            service.settle()
        }
    }

    /// Everything that comes from outside enters here. It may be about giving the fans back, or keep
    /// such a request waiting, so a reading that is still going on makes way for it.
    nonisolated func promptly<Result: Sendable>(
        _ body: @Sendable (isolated ControlService) -> Result
    ) async -> Result {
        line.enter()
        return await run { service in
            service.line.leave()
            return body(service)
        }
    }

    private func run<Result: Sendable>(_ body: @Sendable (isolated ControlService) -> Result) -> Result {
        body(self)
    }

    /// Earlier requests to start and earlier signs of life do not count from here on, whether they
    /// are waiting here or still on their way.
    func beginEpoch() {
        epoch = Self.newEpoch()
        settleRequests()
    }

    /// Whatever was asked for on the command line until now does not count any more: neither the request
    /// that waits here nor one that has yet to arrive. How long it was on its way makes no difference.
    func settleRequests() {
        requestsSettledAt = clock.now()
        cancelPendingRequest()
    }

    /// Random, so that a new instance does not repeat one. Not a secret: who may do what depends on the
    /// connection alone. Small enough to survive as a JSON number in any reader.
    private static func newEpoch() -> UInt64 { .random(in: 1...(1 << 53)) }

    /// True when Windlet has nothing left to return.
    public var isHandedOver: Bool {
        if case .none = control { return true }
        return false
    }

    /// True when it makes no sense to hold up the Mac's sleep or the end of this process for the fans:
    /// macOS has them, or Windlet only watches those that are out.
    public var hasNothingToWaitFor: Bool {
        guard case .unconfirmed(let handoff) = control else { return isHandedOver }
        return !handoff.contested.isEmpty && handoff.toReturn.isEmpty
    }

    /// True when the process could end now without anyone noticing.
    public var isIdle: Bool { isHandedOver && session == nil }

    // MARK: - Reading

    private func discoverIfNeeded() {
        // A sensor that does not answer right after a wake may do so a moment later.
        let isIncomplete = inventory?.missingSensors.isEmpty == false
        let isOld = discoveredAt.map { clock.now().since($0) >= configuration.lateRetryInterval } ?? true
        guard inventory == nil || isInventoryStale || (isIncomplete && isOld) else { return }
        discoveredAt = clock.now()
        do {
            inventory = try reader.discover()
            discoveryFailure = nil
        } catch {
            inventory = nil
            discoveryFailure = error
        }
        isInventoryStale = false
        hasLegacyController = host.isLegacyControllerRunning()
    }

    /// Returns false if the reading was cut short because someone is waiting. Then nothing may be
    /// concluded from it.
    @discardableResult
    func readTelemetry(isInterruptible: Bool = false) -> Bool {
        // The limits of a fan must not change while Windlet holds it.
        if !isHolding { discoverIfNeeded() }
        isReadingOwed = false
        guard let inventory else {
            telemetry = assessor.failure(discoveryFailure ?? .unavailable)
            return true
        }
        do {
            let start = clock.now()
            let sample = try reader.sample(inventory, while: {
                if isInterruptible, !line.isEmpty { isReadingOwed = true }
                // One that takes too long would be discarded anyway.
                return !isReadingOwed && clock.now().since(start) <= assessor.maximumReadTime
            })
            if isReadingOwed { return false }
            telemetry = assessor.assess(sample, inventory: inventory, now: clock.now())
        } catch {
            telemetry = assessor.failure(error)
        }
        compareReadingWithHandoff()
        // A changed or unreadable fan layout is discovered afresh, but never while holding fans.
        let needsRediscovery = telemetry.problems.contains {
            switch $0 {
            case .fanCountChanged, .readFailed: true
            default: false
            }
        }
        if needsRediscovery, !isHolding { isInventoryStale = true }
        return true
    }

    var isHolding: Bool {
        if case .holding = control { return true }
        return false
    }

    // MARK: - Deciding

    private func considerTakingOver() {
        guard let session, session.isOwnerPresent, !isAsleep, !isStopping, let profile = inventory?.profile else {
            lastDecision = nil
            return
        }
        let decidedAt = clock.now()
        let decision = engine.decide(DecisionInput(
            now: decidedAt,
            telemetry: telemetry,
            ownership: .system,
            policy: session.policy,
            pressure: conditions.pressure,
            power: conditions.power,
            extremeCelsius: profile.extremeCelsius
        ))
        lastDecision = decision
        if case .takeOver(let targets) = decision.action {
            takeOver(targets, because: cause(of: decision, policy: session.policy), decidedAt: decidedAt)
        }
    }

    private func cause(of decision: Decision, policy: AdaptivePolicy) -> StatusReport.Message {
        if decision.isProtective { return StatusReport.Message(decision.reason) }
        let start = policy.targetCelsius + configuration.tuning.entryMargin
        return StatusReport.Message(
            code: "sustained-heat",
            text: "The Mac stayed at \(start.degreesText) or more for \(configuration.tuning.entryDwell.shortText)."
        )
    }

    private func regulate(_ fans: [FanVerifier]) {
        guard let session, let profile = inventory?.profile else { return release(.controlNotAllowed) }
        let decidedAt = clock.now()
        var fans = fans
        for index in fans.indices {
            if let state = telemetry.fans.first(where: { $0.id == fans[index].fan.id }) {
                fans[index].evaluate(state, now: decidedAt)
            } else {
                fans[index].didNotRead()
            }
        }
        control = .holding(fans)
        if fans.allSatisfy({ $0.verdict == .verified }) { hasVerifiedTakeover = true }

        let wasProtecting = lastDecision?.isProtective ?? false
        let decision = engine.decide(DecisionInput(
            now: decidedAt,
            telemetry: telemetry,
            ownership: .windlet(fans.map {
                ControlledFan(
                    descriptor: $0.fan, accepted: $0.accepted, isOwedTarget: $0.isOwedTarget, verdict: $0.verdict
                )
            }),
            policy: session.policy,
            pressure: conditions.pressure,
            power: conditions.power,
            extremeCelsius: profile.extremeCelsius
        ))
        lastDecision = decision
        if case .maximumCooling(let trigger) = decision.reason, !wasProtecting { log(.protecting(trigger)) }

        switch decision.action {
        case .release(let reason): release(reason)
        case .setTargets(let targets): write(targets, decidedAt: decidedAt)
        case .hold, .takeOver, .leaveWithSystem: break
        }
    }

    // MARK: - Writing

    private func takeOver(
        _ targets: [FanTarget], because cause: StatusReport.Message, decidedAt: MonotonicInstant
    ) {
        hasLegacyController = host.isLegacyControllerRunning()
        guard writer != nil, blockers().isEmpty else { return endSession(.controlNotAllowed) }
        if let expiry = session?.expiry(at: clock.now()) { return endSession(expiry.reason, since: expiry.since) }
        // The record comes first. If it cannot be written, a crash could not be cleaned up.
        do {
            try records.save(OwnershipRecord(bootSession: configuration.bootSession, fans: targets.map(\.fan.id)))
        } catch {
            return endSession(.recordKeepingFailed)
        }

        // From here on every way out goes through a handoff of all fans, touched or not.
        control = .holding(targets.map { target in
            let speed = telemetry.fans.first { $0.id == target.fan.id }?.actualRPM ?? 0
            return FanVerifier(fan: target.fan, initialRPM: speed, at: decidedAt)
        })
        hasVerifiedTakeover = false
        lastRelease = nil
        for target in targets {
            guard perform(on: target.fan.id, decidedAt: decidedAt, { writer throws(HardwareFailure) in
                try writer.takeControl(of: target.fan.id)
            }) else { return }
        }
        log(.tookOver(targets))
        note(.tookOver, cause)
        write(targets, decidedAt: decidedAt)
    }

    /// Writes targets to the fans that have reported forced mode. A target sent earlier than that
    /// is overwritten by the firmware, so the others get theirs in a later cycle: a fresh one, and
    /// soon, because a fan in forced mode does not keep waiting for it.
    private func write(_ targets: [FanTarget], decidedAt: MonotonicInstant) {
        for target in targets { update(target.fan.id) { $0.willCommand(target.rpm) } }
        for target in targets {
            let id = target.fan.id
            let look = Result { () throws(HardwareFailure) in try reader.mode(of: id) }
            guard look == .success(.forced) else {
                let now = clock.now()
                if let fault = update(id, { $0.didNotCommand(after: look, at: now) }) ?? nil {
                    return release(.fan(id, fault))
                }
                // One fan that cannot be reached must not keep the other from its target.
                continue
            }
            guard perform(on: id, decidedAt: decidedAt, { writer throws(HardwareFailure) in
                try writer.setTarget(target.rpm, of: target.fan)
            }) else { return }
            update(id) { $0.didCommand(target.rpm, at: decidedAt) }
        }
    }

    /// Changes what is known about one fan, if Windlet still has it.
    @discardableResult
    private func update<Result>(_ id: FanID, _ change: (inout FanVerifier) -> Result) -> Result? {
        guard case .holding(var fans) = control, let index = fans.firstIndex(where: { $0.fan.id == id }) else { return nil }
        let result = change(&fans[index])
        control = .holding(fans)
        return result
    }

    /// Lets go if a fan has waited too long for a target. Asked in every cycle, before and after the
    /// reading, because neither a hold nor a slow or missing reading may stretch this.
    private func releaseFansWithoutTarget() {
        guard case .holding(let fans) = control else { return }
        let now = clock.now()
        for fan in fans {
            if let fault = fan.overdueTarget(at: now) { return release(.fan(fan.fan.id, fault)) }
        }
    }

    /// Runs one write if it is still justified at this very moment. On any doubt or failure it
    /// releases everything and returns false, and the caller must stop.
    private func perform(
        on fan: FanID,
        decidedAt: MonotonicInstant,
        _ operation: (any FanHardwareWriting) throws(HardwareFailure) -> Void
    ) -> Bool {
        guard isHolding, let writer else { return false }
        guard let session else {
            release(.controlNotAllowed)
            return false
        }
        // The write before this one may have taken long enough for the session to run out.
        let now = clock.now()
        if let expiry = session.expiry(at: now) {
            endSession(expiry.reason, since: expiry.since)
            return false
        }
        guard now.since(decidedAt) <= configuration.maximumDecisionAge else {
            release(.timeGap)
            return false
        }
        do {
            try operation(writer)
            heartbeat.beat()
            return true
        } catch {
            release(.fan(fan, .writeFailed(error)))
            return false
        }
    }

    // MARK: - Sessions

    private func endSessionIfDue() {
        guard let session, !isAsleep else { return }
        if conditions.activeUser != session.owner.user {
            endSession(.userSwitched)
        } else if let expiry = session.expiry(at: clock.now()) {
            endSession(expiry.reason, since: expiry.since)
        }
    }

    /// Ends the session and, if Windlet has the fans, starts returning them immediately.
    ///
    /// - Parameter event: when the reason came up, if that was before now.
    func endSession(_ reason: ReleaseReason, since event: MonotonicInstant? = nil) {
        if isHolding { return release(reason, since: event) }
        guard session != nil else { return }
        session = nil
        log(.sessionEnded(reason))
        note(.ended, StatusReport.Message(reason))
        if isHandedOver { lastRelease = (reason, isConfirmed: authority() == .macOS) }
    }

    /// Lets go of the fans. Does nothing if Windlet does not have them.
    func release(_ reason: ReleaseReason, since event: MonotonicInstant? = nil) {
        guard case .holding(let fans) = control else { return }
        log(.releasing(reason))
        if !reason.keepsSession { session = nil }
        lastRelease = (reason, isConfirmed: false)
        beginHandoff(of: fans.map(\.fan.id), since: event)
    }

    func note(_ kind: StatusReport.Transition.Kind, _ reason: StatusReport.Message) {
        transitionCount += 1
        transitions.append(Transition(id: transitionCount, kind: kind, reason: reason, at: clock.now()))
        transitions = transitions.suffix(12)
    }

    /// Somewhere else each time, so that the numbers of two instances do not meet.
    private static func newTransitionCount() -> Int { .random(in: 1...(1 << 40)) }

    /// Why Windlet may not control the fans right now, from what is known without reading again.
    func blockers() -> [ControlBlocker] {
        if !configuration.standingBlockers.isEmpty { return configuration.standingBlockers }
        if isStopping { return [.serviceStopping] }
        if writer == nil { return [.hardwareUnavailable("no write access")] }
        if let accessFailure { return [.hardwareUnavailable("no write access, \(accessFailure.summary)")] }
        if !hasSleepWarnings { return [.noSleepWarning] }
        guard let inventory else {
            return [.hardwareUnavailable((discoveryFailure ?? .unavailable).summary)]
        }
        guard let profile = inventory.profile else { return [.unsupportedModel(configuration.host.model)] }
        var blockers: [ControlBlocker] = []
        if inventory.fans.count != profile.fanCount {
            blockers.append(.unexpectedFans(expected: profile.fanCount, found: inventory.fans.count))
        }
        if !inventory.missingSensors.isEmpty {
            blockers.append(.incompleteSensorMap(inventory.missingSensors.map(\.key)))
        }
        if hasLegacyController { blockers.append(.legacyController) }
        return blockers
    }

    /// Finds out whether writing would work, without writing. A connection that could not be opened
    /// gets another chance here, under the same conditions as the first time.
    func refreshWriteAccess() {
        guard let writer else { return }
        do {
            try writer.checkAccess()
            if accessFailure != nil { writeAccessReturned() }
            accessFailure = nil
        } catch {
            accessFailure = error
            nextAccessCheck = clock.now() + configuration.lateRetryInterval
        }
    }

    private func retryWriteAccessIfDue() {
        if accessFailure != nil, let nextAccessCheck, clock.now() >= nextAccessCheck { refreshWriteAccess() }
    }

    // MARK: - Scheduling

    /// Registers the loop that runs this service. It is called when something is due before the time
    /// the last `tick()` returned, and at no other time.
    func callWhenDueSooner(_ ringer: @escaping @Sendable () -> Void) {
        self.ringer = ringer
    }

    /// Belongs at the end of everything that changes the state between two cycles.
    func settle() {
        publish()
        let due = clock.now() + delayUntilNextTick()
        guard let planned = dueAt, due < planned else { return }
        dueAt = due
        ringer?()
    }

    private func planNextCycle() -> Duration {
        let delay = delayUntilNextTick()
        dueAt = clock.now() + delay
        return delay
    }

    private func delayUntilNextTick() -> Duration {
        let now = clock.now()
        // After a wake, or a reading that was cut short, there is nothing to go by yet.
        if isReadingOwed, hasTimeToRead { return .milliseconds(50) }
        var delay = configuration.cycle
        switch control {
        case .returning(let handoff):
            delay = handoff.nextStep.since(now)
        case .unconfirmed(let handoff) where handoff.automaticSince != nil:
            delay = configuration.recheck
        case .holding(let fans):
            if !hasVerifiedTakeover || lastDecision?.recheckSoon == true || fans.contains(where: \.isOwedTarget) {
                delay = configuration.recheck
            }
            // Not at the pace of the rechecks, but when it is due.
            for deadline in fans.compactMap(\.targetDeadline) { delay = min(delay, deadline.since(now)) }
        case .none, .unconfirmed:
            break
        }
        // Wake up exactly when the session is due rather than up to a cycle later. While the Mac sleeps no
        // deadline counts, although macOS may let this process run in between. `wake()` decides about them.
        if let session, !isAsleep {
            delay = min(delay, session.leaseEndsAt.since(now), session.endsAt?.since(now) ?? delay)
        }
        return max(delay, .milliseconds(50))
    }
}

extension Decision {
    var isProtective: Bool {
        if case .maximumCooling = reason { return true }
        return false
    }
}
