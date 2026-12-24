import Foundation
import WindletCore

extension ControlService {
    private static let timeLimits: ClosedRange<Double> = 60...(24 * 60 * 60)
    private static let requestLifetime: Duration = .seconds(10)

    public func peerConnected(_ peer: Peer) {
        if peer.role == .app { connectedApps.insert(peer) }
    }

    /// The owner vanished. Do not wait for its lease to run out.
    public func peerDisconnected(_ peer: Peer) {
        connectedApps.remove(peer)
        guard let session, session.owner == peer else { return }
        endSession(.ownerDisconnected)
        publish()
    }

    /// Decodes, validates and carries out one request.
    ///
    /// Everything is checked again here, whatever the client may already have checked. `peer`
    /// describes the connection the request arrived on and does not come from the request.
    public nonisolated func handle(_ payload: Data, from peer: Peer) async -> ServiceReply {
        do {
            let request = try ServiceProtocol.decodeRequest(payload)
            return await handle(request, from: peer)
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
        guard request.protocolVersion == ServiceProtocol.version else {
            return .rejected(.incompatibleVersion(expected: ServiceProtocol.version, received: request.protocolVersion))
        }
        do {
            let reply = try carryOut(request.command, from: peer)
            publish()
            return reply
        } catch {
            // A refusal can still have ended an expired session.
            publish()
            return .rejected(error)
        }
    }

    private func carryOut(_ command: ServiceCommand, from peer: Peer) throws(Rejection) -> ServiceReply {
        switch command {
        case .status:
            break
        case .begin(let request):
            return try begin(request, from: peer)
        case .renew(let id, let sequence):
            try renew(id, sequence: sequence, from: peer)
        case .update(let id, let policy, let timeLimit):
            try update(id, policy: policy, timeLimit: timeLimit, from: peer)
        case .release(let isQuitting):
            try giveBack(isQuitting ? .ownerQuit : .requested, from: peer)
        case .requestAdaptive(let request):
            try queue(request, from: peer)
            return .requestQueued(id: request.id)
        case .answerRequest(let id, let isAccepted):
            try answer(id, isAccepted: isAccepted, from: peer)
        case .requestOutcome(let id):
            return .requestOutcome(try outcome(of: id, from: peer))
        }
        publish()
        return board.reply(to: peer)
    }

    // MARK: - Session commands, for the app

    private func begin(_ request: BeginSession, from peer: Peer) throws(Rejection) -> ServiceReply {
        try requireActiveUser(peer, role: .app)
        let blockers = blockers()
        guard writer != nil, blockers.isEmpty, !isStopping else {
            throw .controlUnavailable(blockers.map(StatusReport.Message.init))
        }
        guard isHandedOver else { throw .handoffPending }
        guard session == nil else { throw .sessionExists }
        if configuration.supervisedLimit != nil, !request.isSupervised { throw .supervisionRequired }

        let now = clock.now()
        let session = Session(
            id: UUID(),
            owner: peer,
            startedAt: now,
            policy: request.policy,
            endsAt: try end(after: request.timeLimit, startedAt: now),
            leaseEndsAt: now + configuration.lease
        )
        self.session = session
        engine.reset()
        lastRelease = nil
        lastDecision = nil
        log(.sessionBegan(target: request.policy.targetCelsius))
        publish()
        return .began(SessionGrant(id: session.id, leaseSeconds: configuration.lease.inSeconds), board.report())
    }

    private func renew(_ id: UUID, sequence: UInt64, from peer: Peer) throws(Rejection) {
        let current = try ownedSession(id, peer: peer)
        guard sequence > current.lastSequence else { throw .staleSequence }
        session?.lastSequence = sequence
        session?.leaseEndsAt = clock.now() + configuration.lease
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
        guard host.conditions().activeUser == peer.user else {
            endSession(.userSwitched)
            throw .notActiveUser
        }
        // A renewal that arrives after the lease ended cannot bring it back.
        guard clock.now() < session.leaseEndsAt else {
            endSession(.leaseExpired)
            throw .unknownSession
        }
        return session
    }

    // MARK: - Returning to System, for everyone involved

    /// Depends on nothing but who is asking: not on settings, sensors, compatibility or a session.
    private func giveBack(_ reason: ReleaseReason, from peer: Peer) throws(Rejection) {
        let isInvolved = peer.user == 0
            || peer.user == session?.owner.user
            || peer.user == host.conditions().activeUser
        guard isInvolved else { throw .notActiveUser }
        endSession(reason)
        retryHandoff()
    }

    // MARK: - Requests from the command line to the app

    private func queue(_ request: AdaptiveRequest, from peer: Peer) throws(Rejection) {
        try requireActiveUser(peer, role: .commandLine)
        let blockers = blockers()
        guard writer != nil, blockers.isEmpty else {
            throw .controlUnavailable(blockers.map(StatusReport.Message.init))
        }
        // Presence can only be confirmed in the app.
        if configuration.supervisedLimit != nil { throw .supervisionRequired }
        try Self.check(timeLimit: request.timeLimit)
        guard connectedApps.contains(where: { $0.user == peer.user }) else { throw .appNotRunning }
        expirePendingRequest()
        guard pendingRequest?.outcome != .waiting else { throw .requestPending }
        pendingRequest = PendingRequest(
            request: request,
            user: peer.user,
            expiresAt: clock.now() + Self.requestLifetime
        )
    }

    private func answer(_ id: UUID, isAccepted: Bool, from peer: Peer) throws(Rejection) {
        try requireActiveUser(peer, role: .app)
        expirePendingRequest()
        guard let pending = pendingRequest, pending.request.id == id, pending.user == peer.user,
              pending.outcome == .waiting
        else { throw .unknownSession }
        pendingRequest?.outcome = isAccepted ? .accepted : .declined
    }

    private func outcome(of id: UUID, from peer: Peer) throws(Rejection) -> AdaptiveRequest.Outcome {
        guard peer.role == .commandLine else { throw .notPermitted }
        expirePendingRequest()
        guard let pending = pendingRequest, pending.request.id == id, pending.user == peer.user else {
            throw .unknownSession
        }
        return pending.outcome
    }

    func expirePendingRequest() {
        guard let pending = pendingRequest, pending.outcome == .waiting, clock.now() >= pending.expiresAt else { return }
        pendingRequest?.outcome = .expired
    }

    private func requireActiveUser(_ peer: Peer, role: Peer.Role) throws(Rejection) {
        guard peer.role == role else { throw .notPermitted }
        guard host.conditions().activeUser == peer.user else { throw .notActiveUser }
    }
}
