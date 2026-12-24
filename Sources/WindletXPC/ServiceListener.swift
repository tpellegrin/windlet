import Foundation
import os
import WindletService

/// The one message XPC carries. Its content is defined and validated by `ServiceProtocol`.
@objc protocol ServiceEndpoint {
    func exchange(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

/// Accepts connections for one role and forwards their requests to the control service.
///
/// The system checks the code requirement before this class hears about a connection. The role
/// belongs to the listener, so a client cannot claim one, and the user comes from the kernel.
public final class ServiceListener: NSObject, NSXPCListenerDelegate, Sendable {
    private static let maximumConnections = 16

    private let listener: UncheckedListener
    private let role: Peer.Role
    private let service: ControlService
    private let connectionCount = OSAllocatedUnfairLock(initialState: 0)

    private struct UncheckedListener: @unchecked Sendable {
        // NSXPCListener is documented as thread-safe but not annotated.
        let value: NSXPCListener
    }

    public convenience init?(machServiceName: String, role: Peer.Role, requirement: CodeRequirement, service: ControlService) {
        self.init(
            listener: NSXPCListener(machServiceName: machServiceName),
            role: role, requirement: requirement, service: service
        )
    }

    init?(listener: NSXPCListener, role: Peer.Role, requirement: CodeRequirement, service: ControlService) {
        guard requirement.compiled() != nil else { return nil }
        self.listener = UncheckedListener(value: listener)
        self.role = role
        self.service = service
        super.init()
        listener.setConnectionCodeSigningRequirement(requirement.text)
        listener.delegate = self
    }

    public func activate() { listener.value.activate() }
    public func invalidate() { listener.value.invalidate() }

    public var activeConnections: Int { connectionCount.withLock { $0 } }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let hasRoom = connectionCount.withLock { count in
            guard count < Self.maximumConnections else { return false }
            count += 1
            return true
        }
        guard hasRoom else { return false }

        let peer = Peer(role: role, user: connection.effectiveUserIdentifier)
        let handler = ConnectionHandler(service: service, peer: peer)
        connection.exportedInterface = NSXPCInterface(with: ServiceEndpoint.self)
        connection.exportedObject = handler
        connection.invalidationHandler = { [connectionCount] in
            handler.close()
            connectionCount.withLock { $0 -= 1 }
        }
        connection.activate()
        return true
    }
}

/// Handles one connection's requests strictly in the order they arrived.
private final class ConnectionHandler: NSObject, ServiceEndpoint, Sendable {
    private struct Job: Sendable {
        let request: Data
        let reply: @Sendable (Data) -> Void
    }

    private static let maximumBacklog = 16

    private let service: ControlService
    private let peer: Peer
    private let jobs: AsyncStream<Job>.Continuation

    init(service: ControlService, peer: Peer) {
        self.service = service
        self.peer = peer
        let (stream, jobs) = AsyncStream<Job>.makeStream(bufferingPolicy: .bufferingOldest(Self.maximumBacklog))
        self.jobs = jobs
        super.init()
        // One task per connection. A disconnect is processed after the requests before it, so a
        // late request can never act for a peer that is already gone.
        Task {
            await service.peerConnected(peer)
            for await job in stream {
                Self.send(await service.handle(job.request, from: peer), to: job.reply)
            }
            await service.peerDisconnected(peer)
        }
    }

    func close() { jobs.finish() }

    func exchange(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        if let status = service.immediateReply(to: request, from: peer) {
            return Self.send(status, to: reply)
        }
        if case .dropped = jobs.yield(Job(request: request, reply: reply)) {
            Self.send(.rejected(.busy), to: reply)
        }
    }

    private static func send(_ reply: ServiceReply, to receiver: @Sendable (Data) -> Void) {
        receiver(ServiceProtocol.encode(reply) ?? Data())
    }
}
