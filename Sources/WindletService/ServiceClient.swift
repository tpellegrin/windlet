import WindletCore

/// How the app and the command line talk to a control service, wherever it runs.
public protocol ServiceClient: Sendable {
    func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply
}

/// Why there is no useful answer. A command that was refused is a `ServiceReply.rejected` instead.
public enum ServiceConnectionFailure: Error, Hashable, Sendable {
    /// Not installed, not approved, not running or gone.
    case unreachable
    case timedOut
    /// Something answered, but it is not signed as Windlet's fan service.
    case wrongIdentity
    case invalidReply
    /// It would not even say how things are, for example because it is of another version.
    case refused(Rejection)

    public var summary: String {
        switch self {
        case .unreachable: "The fan service is not running."
        case .timedOut: "The fan service did not answer in time."
        case .wrongIdentity: "The fan service has the wrong code signature and was not trusted."
        case .invalidReply: "The fan service sent an answer Windlet does not understand."
        case .refused(let rejection): rejection.summary
        }
    }
}

/// Talks to a service in the same process, for simulation and monitoring.
///
/// Requests still go through the encoded form, so nothing works here that could not work remotely.
public struct LocalServiceClient: ServiceClient {
    private let service: ControlService
    private let peer: Peer

    public init(service: ControlService, peer: Peer) {
        self.service = service
        self.peer = peer
    }

    public func connect() async { await service.peerConnected(peer) }
    public func disconnect() async { await service.peerDisconnected(peer) }

    public func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply {
        guard let payload = ServiceProtocol.encode(ServiceRequest(command)) else { throw .invalidReply }
        let reply = if let immediate = service.immediateReply(to: payload, from: peer) {
            immediate
        } else {
            await service.handle(payload, from: peer)
        }
        guard let decoded = ServiceProtocol.encode(reply).flatMap(ServiceProtocol.decodeReply) else {
            throw .invalidReply
        }
        return decoded
    }
}
