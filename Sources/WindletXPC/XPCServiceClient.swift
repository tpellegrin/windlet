import Foundation
import os
import WindletService

/// Talks to the fan service in its own process.
///
/// The service must match a code requirement too. Without that, any program that managed to
/// register the same name could tell the app that everything is fine.
public final class XPCServiceClient: ServiceClient {
    private struct Connection: @unchecked Sendable {
        // NSXPCConnection is documented as thread-safe but not annotated.
        let value: NSXPCConnection
    }

    private let connect: @Sendable () -> NSXPCConnection
    private let requirement: CodeRequirement
    private let timeout: Duration
    private let current = OSAllocatedUnfairLock<Connection?>(initialState: nil)

    public convenience init?(machServiceName: String, requirement: CodeRequirement) {
        self.init(requirement: requirement) {
            NSXPCConnection(machServiceName: machServiceName, options: .privileged)
        }
    }

    init?(
        requirement: CodeRequirement,
        timeout: Duration = .seconds(3),
        connect: @escaping @Sendable () -> NSXPCConnection
    ) {
        guard requirement.compiled() != nil else { return nil }
        self.requirement = requirement
        self.timeout = timeout
        self.connect = connect
    }

    deinit {
        current.withLock { $0 }?.value.invalidate()
    }

    /// Ends the connection. The service returns the fans if this client owned a session.
    public func disconnect() {
        current.withLock { connection in
            defer { connection = nil }
            return connection
        }?.value.invalidate()
    }

    public func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply {
        let reply = try await send(ServiceRequest(command))
        guard case .rejected(.incompatibleVersion(let expected, _)) = reply else { return reply }
        // The service of another version still runs, for example right after an update. It gives the
        // fans back when asked in its own words. For the rest it has to be replaced, which macOS does
        // once nobody is connected to it any more.
        defer { disconnect() }
        guard case .release = command else { return reply }
        return try await send(ServiceRequest(command, protocolVersion: expected))
    }

    private func send(_ request: ServiceRequest) async throws(ServiceConnectionFailure) -> ServiceReply {
        guard let payload = ServiceProtocol.encode(request) else { throw .invalidReply }
        let connection = activeConnection()
        let answer = OneAnswer()

        let result = await withCheckedContinuation { continuation in
            answer.expect(continuation)
            let proxy = connection.value.remoteObjectProxyWithErrorHandler { error in
                answer.deliver(.failure(Self.failure(for: error)))
            }
            guard let endpoint = proxy as? any ServiceEndpoint else {
                return answer.deliver(.failure(.unreachable))
            }
            endpoint.exchange(payload) { answer.deliver(.success($0)) }
            // XPC reports a peer that goes away, but not one that never answers.
            Task { [timeout] in
                try? await Task.sleep(for: timeout)
                answer.deliver(.failure(.timedOut))
            }
        }
        switch result {
        case .failure(let failure):
            // The request may or may not have been carried out. Ending the connection settles it:
            // the service ends any session this client had, or is about to get.
            forget(connection)
            throw failure
        case .success(let reply):
            guard let reply = ServiceProtocol.decodeReply(reply) else { throw .invalidReply }
            return reply
        }
    }

    private func activeConnection() -> Connection {
        current.withLock { current in
            if let current { return current }
            let connection = connect()
            connection.remoteObjectInterface = NSXPCInterface(with: ServiceEndpoint.self)
            connection.setCodeSigningRequirement(requirement.text)
            connection.activate()
            let wrapped = Connection(value: connection)
            current = wrapped
            return wrapped
        }
    }

    /// The next request starts with a fresh connection, and the service sees a new peer.
    private func forget(_ connection: Connection) {
        let isCurrent = current.withLock { current in
            guard current?.value === connection.value else { return false }
            current = nil
            return true
        }
        if isCurrent { connection.value.invalidate() }
    }

    private static func failure(for error: any Error) -> ServiceConnectionFailure {
        let error = error as NSError
        guard error.domain == NSCocoaErrorDomain else { return .unreachable }
        return error.code == NSXPCConnectionCodeSigningRequirementFailure ? .wrongIdentity : .unreachable
    }
}

/// Passes on the first answer and ignores the rest: a reply, an error and the timeout can all
/// happen for the same request, on different threads.
private final class OneAnswer: Sendable {
    typealias Answer = Result<Data, ServiceConnectionFailure>

    private let waiting = OSAllocatedUnfairLock<CheckedContinuation<Answer, Never>?>(initialState: nil)

    func expect(_ continuation: CheckedContinuation<Answer, Never>) {
        waiting.withLock { $0 = continuation }
    }

    func deliver(_ answer: Answer) {
        let continuation = waiting.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(returning: answer)
    }
}
