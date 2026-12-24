import Foundation
import Security
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation
@testable import WindletXPC

/// Real XPC connections, including the system's code signature checks, within this process.
///
/// What this cannot cover: separately signed programs, launchd and running as root. Those need the
/// supervised validation in docs/validation.md.
@Suite(.timeLimit(.minutes(1))) struct ServiceConnectionTests {
    private let mac = SimulatedMac()
    private let service: ControlService

    init() async {
        mac.setConditions { $0.activeUser = getuid() }
        service = mac.makeService()
        await service.start()
        await service.tick()
    }

    /// Matches this process and nothing else.
    private static func ownRequirement() throws -> CodeRequirement {
        var code: SecCode?
        try #require(SecCodeCopySelf([], &code) == errSecSuccess)
        var staticCode: SecStaticCode?
        try #require(SecCodeCopyStaticCode(try #require(code), [], &staticCode) == errSecSuccess)
        var information: CFDictionary?
        try #require(SecCodeCopySigningInformation(try #require(staticCode), [], &information) == errSecSuccess)
        let hash = try #require((information as? [CFString: Any])?[kSecCodeInfoUnique] as? Data)
        return CodeRequirement(uncheckedText: "cdhash H\"\(hash.map { String(format: "%02x", $0) }.joined())\"")
    }

    private static let stranger = CodeRequirement(team: "ZZZZZZZZZZ", identifier: "org.example.stranger", isRelease: false)!

    private func connect(
        role: Peer.Role = .app,
        clientMustBe: CodeRequirement? = nil,
        serviceMustBe: CodeRequirement? = nil,
        timeout: Duration = .seconds(10)
    ) throws -> (listener: ServiceListener, client: XPCServiceClient) {
        struct Endpoint: @unchecked Sendable { let value: NSXPCListenerEndpoint }
        let own = try Self.ownRequirement()
        let anonymous = NSXPCListener.anonymous()
        let endpoint = Endpoint(value: anonymous.endpoint)
        let listener = try #require(ServiceListener(
            listener: anonymous, role: role, requirement: clientMustBe ?? own, service: service
        ))
        listener.activate()
        let client = try #require(XPCServiceClient(requirement: serviceMustBe ?? own, timeout: timeout) {
            NSXPCConnection(listenerEndpoint: endpoint.value)
        })
        return (listener, client)
    }

    private func wait(for condition: () async -> Bool) async throws {
        while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    @Test func aTrustedAppCanStartAndEndASession() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        guard case .began(let grant, let report) = try await client.send(.begin(BeginSession(policy: .standard))) else {
            Issue.record("expected a session")
            return
        }
        #expect(report.session?.configuredTarget == 75)
        guard case .status(let renewed, _) = try await client.send(.renew(session: grant.id, sequence: 1)) else {
            Issue.record("expected a renewal")
            return
        }
        #expect(renewed.session != nil)
        guard case .status(let ended, _) = try await client.send(.release(quitting: true)) else {
            Issue.record("expected the session to end")
            return
        }
        #expect(ended.session == nil)
    }

    @Test func theSystemTurnsStrangersAway() async throws {
        let (listener, client) = try connect(clientMustBe: Self.stranger)
        defer { listener.invalidate() }
        await #expect(throws: ServiceConnectionFailure.self) { try await client.send(.status) }
        #expect(listener.activeConnections == 0, "the connection never reached Windlet's code")
        #expect(await service.connectedApps.isEmpty)
    }

    @Test func theClientRefusesAnImpostor() async throws {
        let (listener, client) = try connect(serviceMustBe: Self.stranger)
        defer { listener.invalidate() }
        await #expect(throws: ServiceConnectionFailure.self) { try await client.send(.status) }
    }

    @Test func theListenerDecidesTheRole() async throws {
        let (listener, client) = try connect(role: .commandLine)
        defer { listener.invalidate() }
        #expect(try await client.send(.begin(BeginSession(policy: .standard))) == .rejected(.notPermitted))
        guard case .status = try await client.send(.status) else {
            Issue.record("the command line may always read the status")
            return
        }
        #expect(await service.connectedApps.isEmpty)
    }

    @Test func theUserComesFromTheConnection() async throws {
        mac.setConditions { $0.activeUser = getuid() + 1 }
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        #expect(try await client.send(.begin(BeginSession(policy: .standard))) == .rejected(.notActiveUser))
    }

    @Test func aLostConnectionEndsTheSessionAndReturnsTheFans() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        mac.setTemperatures(cpu: 97, gpu: 60)
        guard case .began(let grant, _) = try await client.send(.begin(BeginSession(policy: .standard))) else {
            Issue.record("expected a session")
            return
        }
        for sequence in 1...5 {
            mac.advance(by: await service.tick())
            _ = try await client.send(.renew(session: grant.id, sequence: UInt64(sequence)))
        }
        #expect(mac.modes == [1, 1])

        client.disconnect()
        try await wait { mac.modes == [0, 0] }
        #expect(await service.session == nil)
        try await wait { listener.activeConnections == 0 }

        // The same client may come back, but as someone new.
        #expect(try await client.send(.renew(session: grant.id, sequence: 9)) == .rejected(.unknownSession))
    }

    @Test func aStuckLoopStillAnswersStatusAndLimitsTheBacklog() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        _ = try await client.send(.status)
        let unblock = mac.blockCalls()
        let stuck = Task { await service.tick() }
        try await wait { mac.blockedCalls > 0 }

        let replies = await withTaskGroup(of: ServiceReply?.self) { group in
            for _ in 0..<40 { group.addTask { try? await client.send(.renew(session: UUID(), sequence: 1)) } }
            // Some are refused right away. The rest wait until the loop moves again.
            var replies: [ServiceReply?] = []
            for _ in 0..<20 { replies.append(await group.next() ?? nil) }
            #expect(replies.allSatisfy { $0 == .rejected(.busy) })
            if case .status? = try? await client.send(.status) {} else { Issue.record("status must not wait for the loop") }
            unblock()
            for await reply in group { replies.append(reply) }
            return replies
        }
        _ = await stuck.value
        #expect(replies.count == 40)
        #expect(!replies.contains(nil), "every request got an answer")
    }

    @Test func aRequestThatIsNotAnsweredTimesOut() async throws {
        let (listener, client) = try connect(timeout: .milliseconds(50))
        defer { listener.invalidate() }
        let unblock = mac.blockCalls()
        let stuck = Task { await service.tick() }
        try await wait { mac.blockedCalls > 0 }
        await #expect(throws: ServiceConnectionFailure.timedOut) {
            try await client.send(.begin(BeginSession(policy: .standard)))
        }
        unblock()
        _ = await stuck.value
        // The request was carried out late, for a client that had given up. It must not stand.
        try await wait { await service.connectedApps.isEmpty }
        #expect(await service.session == nil)
    }

    @Test func aMissingServiceIsReportedAsSuch() async throws {
        let client = try #require(XPCServiceClient(
            machServiceName: "local.windlet.tests.nothing-here",
            requirement: Self.ownRequirement()
        ))
        await #expect(throws: ServiceConnectionFailure.unreachable) { try await client.send(.status) }
    }
}
