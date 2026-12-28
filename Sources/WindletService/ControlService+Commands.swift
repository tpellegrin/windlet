import Foundation
import WindletCore

extension ControlService {
    private static let timeLimits: ClosedRange<Double> = 60...(24 * 60 * 60)
    /// Counts from the moment a person asked, not from the moment the request arrived.
    private static let requestLifetime: Duration = .seconds(10)

    public func peerConnected(_ peer: Peer) {
        if peer.role == .app { connectedApps.insert(peer) }
    }

    /// The owner vanished. Do not wait for its lease to run out.
    public nonisolated func peerDisconnected(_ peer: Peer) async {
        let noticedAt = clock.now()
        await promptly { $0.forget(peer, since: noticedAt) }
    }

    private func forget(_ peer: Peer, since event: MonotonicInstant) {
        connectedApps.remove(peer)
        // Nobody is left to want the answer.
        if pendingRequest?.requester == peer { cancelPendingRequest() }
        // Nobody is left to give it. Quitting the app settles what was asked of it, also for the next one.
        if peer.role == .app, peer.user == conditions.activeUser, !connectedApps.contains(where: { $0.user == peer.user }) {
            settleRequests()
        }
        if session?.owner == peer { endSession(.ownerDisconnected, since: event) }
        settle()
    }

    /// Decodes, validates and carries out one request.
    ///
    /// Everything is checked again here, whatever the client may already have checked. `peer`
    /// describes the connection the request arrived on and does not come from the request.
    public nonisolated func handle(_ payload: Data, from peer: Peer) async -> ServiceReply {
        let arrivedAt = clock.now()
        do {
            let request = try ServiceProtocol.decodeRequest(payload)
            return await promptly { $0.handle(request, from: peer, arrivedAt: arrivedAt) }
        } catch {
            return .rejected(error)
        }
    }

    /// Answers a status request on the spot, even while the control loop is stuck in a hardware
    /// call. Returns nil for everything else.
    public nonisolated func immediateReply(to payload: Data, from peer: Peer) -> ServiceReply? {
        guard (try? ServiceProtocol.decodeRequest(payload))?.command == .status else { return nil }
        return board.reply(to: peer)
    }

    public func handle(_ request: ServiceRequest, from peer: Peer) -> ServiceReply {
        handle(request, from: peer, arrivedAt: clock.now())
    }

    private func handle(_ request: ServiceRequest, from peer: Peer, arrivedAt: MonotonicInstant) -> ServiceReply {
        guard request.protocolVersion == ServiceProtocol.version || request.isRelease else {
            return .rejected(.incompatibleVersion(expected: ServiceProtocol.version, received: request.protocolVersion))
        }
        // A refusal can still have ended an expired session.
        defer { settle() }
        do {
            return try carryOut(request.command, from: peer, arrivedAt: arrivedAt)
        } catch {
            return .rejected(error)
        }
    }

    private func carryOut(
        _ command: ServiceCommand, from peer: Peer, arrivedAt: MonotonicInstant
    ) throws(Rejection) -> ServiceReply {
        switch command {
        case .status:
            break
        case .begin(let request):
            return try begin(request, from: peer)
        case .renew(let id, let sequence, let epoch):
            try renew(id, sequence: sequence, epoch: epoch, from: peer)
        case .update(let id, let policy, let timeLimit):
            try update(id, policy: policy, timeLimit: timeLimit, from: peer)
        case .release(let isQuitting):
            try giveBack(isQuitting ? .ownerQuit : .requested, from: peer, arrivedAt: arrivedAt)
        case .requestAdaptive(let request):
            try queue(request, from: peer)
            return .requestQueued(id: request.id)
        case .answerRequest(let id, let isAccepted):
            return try answer(id, isAccepted: isAccepted, from: peer)
        case .requestOutcome(let id):
            return .requestOutcome(try outcome(of: id, from: peer))
        }
        publish()
        return board.reply(to: peer)
    }

    // MARK: - Session commands, for the app

    private func begin(_ request: BeginSession, from peer: Peer) throws(Rejection) -> ServiceReply {
        try requireActiveUser(peer, role: .app)
        try requireControl()
        guard isHandedOver else { throw .handoffPending }
        guard session == nil else { throw .sessionExists }
        if configuration.supervisedLimit != nil, !request.isSupervised { throw .supervisionRequired }
        // Whoever sent this had not yet heard of the last return to System, so it is the older wish.
        guard request.epoch == epoch else { throw .superseded }
        return try startSession(
            request.policy, timeLimit: request.timeLimit, owner: peer,
            because: StatusReport.Message(code: "started", text: "Someone started it in the app.")
        )
    }

    private func startSession(
        _ policy: AdaptivePolicy, timeLimit: Double?, owner: Peer, because cause: StatusReport.Message
    ) throws(Rejection) -> ServiceReply {
        let now = clock.now()
        let session = Session(
            id: UUID(),
            owner: owner,
            startedAt: now,
            policy: policy,
            endsAt: try end(after: timeLimit, startedAt: now),
            leaseEndsAt: now + configuration.lease
        )
        self.session = session
        engine.reset()
        lastRelease = nil
        lastDecision = nil
        log(.sessionBegan(target: policy.targetCelsius))
        note(.armed, cause)
        publish()
        return .began(SessionGrant(id: session.id, leaseSeconds: configuration.lease.inSeconds), board.report())
    }

    private func renew(_ id: UUID, sequence: UInt64, epoch: UInt64?, from peer: Peer) throws(Rejection) {
        let current = try ownedSession(id, peer: peer)
        guard sequence > current.lastSequence else { throw .staleSequence }
        // Sent before the Mac went to sleep. It says nothing about whether the app works now.
        guard epoch == self.epoch else { throw .superseded }
        session?.lastSequence = sequence
        session?.leaseEndsAt = clock.now() + configuration.lease
        session?.isOwnerPresent = true
    }

    private func update(
        _ id: UUID,
        policy: AdaptivePolicy,
        timeLimit: TimeLimitChange,
        from peer: Peer
    ) throws(Rejection) {
        let current = try ownedSession(id, peer: peer)
        let endsAt = switch timeLimit {
        case .keep: current.endsAt
        case .remove: try end(after: nil, startedAt: current.startedAt)
        case .set(let seconds): try end(after: seconds, startedAt: current.startedAt)
        }
        session?.policy = policy
        session?.endsAt = endsAt
    }

    /// When a session ends by itself. A supervised session cannot be extended beyond its maximum.
    private func end(after seconds: Double?, startedAt: MonotonicInstant) throws(Rejection) -> MonotonicInstant? {
        let latest = configuration.supervisedLimit.map { startedAt + $0 }
        guard let seconds else { return latest }
        try Self.check(timeLimit: seconds)
        let end = clock.now() + .seconds(seconds)
        return min(end, latest ?? end)
    }

    private static func check(timeLimit: Double?) throws(Rejection) {
        guard let timeLimit else { return }
        guard timeLimit.isFinite, timeLimits.contains(timeLimit) else { throw .invalidTimeLimit }
    }

    /// The session, if it is still valid and this very connection owns it.
    private func ownedSession(_ id: UUID, peer: Peer) throws(Rejection) -> Session {
        guard peer.role == .app else { throw .notPermitted }
        guard let session, session.id == id, session.owner == peer else { throw .unknownSession }
        guard activeUser() == peer.user else {
            endSession(.userSwitched)
            throw .notActiveUser
        }
        // Nothing that arrives after the end can bring a session back.
        if let expiry = session.expiry(at: clock.now()) {
            // Between sleep and the news of waking up, nobody can say how long the app really kept
            // silent. `wake()` settles that.
            if isAsleep, expiry.reason == .leaseExpired { throw .superseded }
            endSession(expiry.reason, since: expiry.since)
            throw .unknownSession
        }
        return session
    }

    // MARK: - Returning to System, for everyone involved

    /// Depends on nothing but who is asking: not on settings, sensors, compatibility or a session.
    private func giveBack(
        _ reason: ReleaseReason, from peer: Peer, arrivedAt: MonotonicInstant
    ) throws(Rejection) {
        let isInvolved = peer.user == 0
            || peer.user == session?.owner.user
            || peer.user == activeUser()
        guard isInvolved else { throw .notActiveUser }
        beginEpoch()
        // If there is nothing to return, the answer still has to describe the fans as they are now.
        if isHandedOver { readTelemetry() }
        endSession(reason, since: arrivedAt)
        // Whoever only quits has not asked for fans that may belong to another app by now.
        retryHandoff(since: arrivedAt, includingContested: reason == .requested)
    }

    // MARK: - Requests from the command line to the app

    private func queue(_ request: AdaptiveRequest, from peer: Peer) throws(Rejection) {
        try requireActiveUser(peer, role: .commandLine)
        expirePendingRequest()
        if let last = pendingRequest, last.request.id == request.id {
            throw last.outcome == .waiting ? .requestPending : .requestClosed
        }
        if let objection = objection(to: request) { throw objection }
        // Each request counts once, whatever the answer is, and never after a newer one.
        if let newestRequestMadeAt, request.madeAt <= newestRequestMadeAt { throw .superseded }
        newestRequestMadeAt = request.madeAt
        try requireControl()
        // Presence can only be confirmed in the app.
        if configuration.supervisedLimit != nil { throw .supervisionRequired }
        try Self.check(timeLimit: request.timeLimit)
        guard connectedApps.contains(where: { $0.user == peer.user }) else { throw .appNotRunning }
        guard pendingRequest?.outcome != .waiting else { throw .requestPending }
        pendingRequest = PendingRequest(request: request, requester: peer)
    }

    /// Why a request from the command line does not count, or nil if it does. Asked when it arrives and
    /// again when it is carried out.
    private func objection(to request: AdaptiveRequest) -> Rejection? {
        let now = clock.now()
        // Nobody can have asked later than now. Such a time comes from another clock and proves nothing.
        if request.madeAt > now { return .malformed }
        // At the very same moment the order is unknown, so what ends things comes first.
        if request.madeAt <= requestsSettledAt { return .superseded }
        // Only now is it certain that this is a time one can calculate with.
        return now.since(request.madeAt) < Self.requestLifetime ? nil : .requestExpired
    }

    /// Checks the stored request, carries it out and records what came of it, all in one step. The app
    /// only says yes or no, so a late yes cannot start anything the service no longer knows about.
    private func answer(_ id: UUID, isAccepted: Bool, from peer: Peer) throws(Rejection) -> ServiceReply {
        guard peer.role == .app else { throw .notPermitted }
        expirePendingRequest()
        guard var pending = pendingRequest, pending.request.id == id, pending.requester.user == peer.user,
              pending.outcome == .waiting
        else { throw .requestClosed }
        // Carrying it out may begin a session, which cancels the request. What happened to it is decided here.
        defer { pendingRequest = pending }
        guard isAccepted else {
            pending.outcome = .declined
            return board.reply(to: peer)
        }
        do {
            let reply = try carryOut(pending.request, for: peer)
            pending.outcome = .accepted
            return reply
        } catch {
            pending.outcome = .refused(error)
            throw error
        }
    }

    private func carryOut(_ request: AdaptiveRequest, for peer: Peer) throws(Rejection) -> ServiceReply {
        try requireActiveUser(peer, role: .app)
        if configuration.supervisedLimit != nil { throw .supervisionRequired }
        if let session {
            guard session.owner == peer else { throw .sessionExists }
            let limit = request.timeLimit.map(TimeLimitChange.set) ?? .remove
            try update(session.id, policy: request.policy, timeLimit: limit, from: peer)
            publish()
            return board.reply(to: peer)
        }
        try requireControl()
        guard isHandedOver else { throw .handoffPending }
        return try startSession(
            request.policy, timeLimit: request.timeLimit, owner: peer,
            because: StatusReport.Message(code: "started", text: "Someone started it from the command line.")
        )
    }

    private func outcome(of id: UUID, from peer: Peer) throws(Rejection) -> AdaptiveRequest.Outcome {
        guard peer.role == .commandLine else { throw .notPermitted }
        expirePendingRequest()
        guard let pending = pendingRequest, pending.request.id == id, pending.requester.user == peer.user else {
            throw .requestClosed
        }
        return pending.outcome
    }

    func expirePendingRequest() {
        guard let pending = pendingRequest, pending.outcome == .waiting else { return }
        switch objection(to: pending.request) {
        case .requestExpired?:
            pendingRequest?.outcome = .expired
        case nil where activeUser() == pending.requester.user:
            break
        default:
            cancelPendingRequest()
        }
    }

    func cancelPendingRequest() {
        if pendingRequest?.outcome == .waiting { pendingRequest?.outcome = .cancelled }
    }

    /// Everything that has to be in order before anyone may even ask for a session.
    private func requireControl() throws(Rejection) {
        refreshWriteAccess()
        let blockers = blockers()
        guard writer != nil, blockers.isEmpty else {
            throw .controlUnavailable(blockers.map(StatusReport.Message.init))
        }
    }

    private func requireActiveUser(_ peer: Peer, role: Peer.Role) throws(Rejection) {
        guard peer.role == role else { throw .notPermitted }
        guard activeUser() == peer.user else { throw .notActiveUser }
    }

    /// Who is at the screen right now. A change that no cycle has noticed yet counts from here on.
    private func activeUser() -> UInt32? {
        conditions.activeUser = host.conditions().activeUser
        return conditions.activeUser
    }
}
