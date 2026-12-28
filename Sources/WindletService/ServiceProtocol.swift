import Foundation
import WindletCore

/// The complete vocabulary between clients and the control service.
///
/// There is no way to name an SMC key, a fan speed, a file or a program. A client can state a
/// preference, prove it is still there, or give the fans back.
public enum ServiceProtocol {
    public static let version = 3
    /// Requests are a few hundred bytes. Anything much larger is not a request.
    public static let maximumRequestBytes = 8 * 1024
    public static let maximumReplyBytes = 64 * 1024

    public static func encode(_ request: ServiceRequest) -> Data? { try? JSONEncoder().encode(request) }
    public static func encode(_ reply: ServiceReply) -> Data? { try? JSONEncoder().encode(reply) }

    public static func decodeReply(_ payload: Data) -> ServiceReply? {
        guard payload.count <= maximumReplyBytes else { return nil }
        return try? JSONDecoder().decode(ServiceReply.self, from: payload)
    }

    /// Accepts only a well-formed request of the current version, with one exception: giving the fans
    /// back works across versions, for example right after an update.
    static func decodeRequest(_ payload: Data) throws(Rejection) -> ServiceRequest {
        guard payload.count <= maximumRequestBytes else { throw .malformed }
        // The version comes first, so a newer client gets a useful answer even if the rest of its
        // message means nothing here.
        struct Envelope: Decodable { var protocolVersion: Int }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: payload) else { throw .malformed }
        let request = try? JSONDecoder().decode(ServiceRequest.self, from: payload)
        guard envelope.protocolVersion == version || request?.isRelease == true else {
            throw .incompatibleVersion(expected: version, received: envelope.protocolVersion)
        }
        guard let request else { throw .malformed }
        return request
    }
}

public struct ServiceRequest: Codable, Hashable, Sendable {
    public var protocolVersion: Int
    public var command: ServiceCommand

    public init(_ command: ServiceCommand, protocolVersion: Int = ServiceProtocol.version) {
        self.protocolVersion = protocolVersion
        self.command = command
    }

    var isRelease: Bool {
        if case .release = command { return true }
        return false
    }
}

public enum ServiceCommand: Codable, Hashable, Sendable {
    case status
    /// App only. Starts the one session that may lead to fan control.
    case begin(BeginSession)
    /// App only. Keeps the session alive; the service releases the fans when this stops.
    ///
    /// The epoch is the one from the latest report. It shows that this was sent after the last wake.
    case renew(session: UUID, sequence: UInt64, epoch: UInt64?)
    /// App only. Changes a running session without giving the fans back in between.
    case update(session: UUID, policy: AdaptivePolicy, timeLimit: TimeLimitChange)
    /// Always available: ends any session and returns the fans to macOS. Nothing that was asked for
    /// earlier can start one afterwards.
    case release(quitting: Bool)
    /// Command line only. Asks the running app to start a session, or to change the one it has. Counts
    /// once. A person who still wants it after a refusal has to ask again, and that is a new request.
    case requestAdaptive(AdaptiveRequest)
    /// App only. On a yes the service carries out the request as it was stored, and the session then
    /// belongs to the app.
    case answerRequest(id: UUID, isAccepted: Bool)
    case requestOutcome(id: UUID)
}

public struct BeginSession: Codable, Hashable, Sendable {
    public var policy: AdaptivePolicy
    /// The session ends by itself after this many seconds. Nil means until it is ended.
    public var timeLimit: Double?
    /// Supervised validation builds require the operator to confirm that they are present.
    public var isSupervised: Bool
    /// From the report the person had in front of them. If the fans were returned since then, this
    /// request came too late to count.
    public var epoch: UInt64?

    public init(policy: AdaptivePolicy, timeLimit: Double? = nil, isSupervised: Bool = false, epoch: UInt64?) {
        self.policy = policy
        self.timeLimit = timeLimit
        self.isSupervised = isSupervised
        self.epoch = epoch
    }
}

public enum TimeLimitChange: Codable, Hashable, Sendable {
    case keep
    case remove
    /// Seconds from now.
    case set(Double)
}

public struct AdaptiveRequest: Codable, Hashable, Sendable {
    public var id: UUID
    public var policy: AdaptivePolicy
    public var timeLimit: Double?
    /// When the person asked, on the clock that all processes of a Mac share (`SystemMonotonicClock`).
    ///
    /// Taken before anything could hold the request up. It puts the request in order with a return to
    /// System and gives it an age. It gives no rights: who may ask depends on the connection alone.
    public var madeAt: MonotonicInstant

    public init(id: UUID = UUID(), policy: AdaptivePolicy, timeLimit: Double? = nil, madeAt: MonotonicInstant) {
        self.id = id
        self.policy = policy
        self.timeLimit = timeLimit
        self.madeAt = madeAt
    }

    public enum Outcome: Codable, Hashable, Sendable {
        case waiting
        /// Carried out.
        case accepted
        case declined
        /// The app did not answer in time.
        case expired
        /// Overtaken by events: the fans were returned, a session began or ended, the user changed,
        /// the Mac slept, the app quit, or whoever asked is gone.
        case cancelled
        /// The app agreed, but the service could not do it.
        case refused(Rejection)
    }
}

public struct SessionGrant: Codable, Hashable, Sendable {
    public var id: UUID
    public var leaseSeconds: Double
}

public enum ServiceReply: Codable, Hashable, Sendable {
    case status(StatusReport, request: AdaptiveRequest?)
    case began(SessionGrant, StatusReport)
    case requestQueued(id: UUID)
    case requestOutcome(AdaptiveRequest.Outcome)
    case rejected(Rejection)
}

/// Why the service refused a request.
public enum Rejection: Error, Codable, Hashable, Sendable {
    case incompatibleVersion(expected: Int, received: Int)
    case malformed
    case notPermitted
    case notActiveUser
    case controlUnavailable([StatusReport.Message])
    case sessionExists
    /// The session ended, expired or belongs to someone else.
    case unknownSession
    case staleSequence
    /// Sent before the fans were last returned on request, or before the Mac last woke up. For a request
    /// from the command line: made before anything that would have cancelled it here, or before one that
    /// has already arrived.
    case superseded
    /// The request was answered, cancelled or left waiting too long.
    case requestClosed
    /// The request was on its way for too long.
    case requestExpired
    case supervisionRequired
    /// The previous return to macOS is not confirmed yet.
    case handoffPending
    case appNotRunning
    case requestPending
    /// Too many unanswered requests on one connection.
    case busy
    case invalidTimeLimit

    public var summary: String {
        switch self {
        case .incompatibleVersion(let expected, let received):
            "The app and its fan service do not match (version \(received), expected \(expected)). "
                + "That is normal for a minute after an update. If it stays this way, restart the Mac."
        case .malformed: "The request was not valid."
        case .notPermitted: "This program may not do that."
        case .notActiveUser: "Only the user at the screen can change fan control."
        case .controlUnavailable(let blockers): blockers.map(\.text).joined(separator: " ")
        case .sessionExists: "Another Windlet session is already active."
        case .unknownSession: "That session has ended."
        case .staleSequence: "The request arrived out of order."
        case .superseded:
            "The fans were returned to macOS, or the Mac woke up, in the meantime. Start again if you still want to."
        case .requestClosed: "That request no longer applies."
        case .requestExpired: "The request took too long to reach the fan service, so it did not count."
        case .supervisionRequired:
            "This validation build starts Adaptive only in the app, after the operator confirms they are present."
        case .handoffPending: "The last return to macOS is not confirmed yet."
        case .appNotRunning: "Open the Windlet app first. It owns every fan control session."
        case .requestPending: "The Windlet app is still answering an earlier request."
        case .busy: "The fan service has too many requests waiting."
        case .invalidTimeLimit: "The time limit must be between 1 minute and 24 hours."
        }
    }
}

/// Who is asking. Filled in by the transport from facts the system vouches for, never by the client.
public struct Peer: Hashable, Sendable {
    public enum Role: String, Sendable {
        case app
        case commandLine
    }

    /// Unique per connection, so a session cannot outlive or move between connections.
    public let connection: UUID
    public let role: Role
    public let user: UInt32

    public init(connection: UUID = UUID(), role: Role, user: UInt32) {
        self.connection = connection
        self.role = role
        self.user = user
    }
}
