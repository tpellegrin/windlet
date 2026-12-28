import Foundation
import os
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

    private func connect(
        role: Peer.Role = .app,
        clientMustBe: CodeRequirement? = nil,
        serviceMustBe: CodeRequirement? = nil,
        timeout: Duration = .seconds(10)
    ) throws -> (listener: ServiceListener, client: XPCServiceClient) {
        try TestConnection.open(
            to: service, role: role, clientMustBe: clientMustBe, serviceMustBe: serviceMustBe, timeout: timeout
        )
    }

    /// What the app does when someone presses the button: it quotes the report they looked at.
    private func begin(_ client: XPCServiceClient) async throws -> ServiceReply {
        guard case .status(let report, _) = try await client.send(.status) else { throw ServiceConnectionFailure.invalidReply }
        return try await client.send(.begin(BeginSession(policy: .standard, epoch: report.epoch)))
    }

    private func wait(for condition: () async -> Bool) async throws {
        while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
    }

    @Test func aTrustedAppCanStartAndEndASession() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        guard case .began(let grant, let report) = try await begin(client) else {
            Issue.record("expected a session")
            return
        }
        #expect(report.session?.configuredTarget == 75)
        let renewal = ServiceCommand.renew(session: grant.id, sequence: 1, epoch: report.epoch)
        guard case .status(let renewed, _) = try await client.send(renewal) else {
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
        let (listener, client) = try connect(clientMustBe: TestConnection.stranger)
        defer { listener.invalidate() }
        await #expect(throws: ServiceConnectionFailure.self) { try await client.send(.status) }
        #expect(listener.activeConnections == 0, "the connection never reached Windlet's code")
        #expect(await service.connectedApps.isEmpty)
    }

    @Test func theClientRefusesAnImpostor() async throws {
        let (listener, client) = try connect(serviceMustBe: TestConnection.stranger)
        defer { listener.invalidate() }
        await #expect(throws: ServiceConnectionFailure.self) { try await client.send(.status) }
    }

    @Test func theListenerDecidesTheRole() async throws {
        let (listener, client) = try connect(role: .commandLine)
        defer { listener.invalidate() }
        #expect(try await begin(client) == .rejected(.notPermitted))
        guard case .status(let report, _) = try await client.send(.status) else {
            Issue.record("the command line may always read the status")
            return
        }
        #expect(report.epoch == nil, "it cannot start anything, so it does not learn what that takes")
        #expect(await service.connectedApps.isEmpty)
    }

    @Test func theUserComesFromTheConnection() async throws {
        mac.setConditions { $0.activeUser = getuid() + 1 }
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        #expect(try await begin(client) == .rejected(.notActiveUser))
    }

    @Test func aLostConnectionEndsTheSessionAndReturnsTheFans() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        mac.setTemperatures(cpu: 97, gpu: 60)
        guard case .began(let grant, let report) = try await begin(client) else {
            Issue.record("expected a session")
            return
        }
        for sequence in 1...5 {
            mac.advance(by: await service.tick())
            _ = try await client.send(.renew(session: grant.id, sequence: UInt64(sequence), epoch: report.epoch))
        }
        #expect(mac.modes == [1, 1])

        client.disconnect()
        try await wait { mac.macOSHasFans }
        #expect(await service.session == nil)
        try await wait { listener.activeConnections == 0 }

        // The same client may come back, but as someone new.
        #expect(
            try await client.send(.renew(session: grant.id, sequence: 9, epoch: report.epoch)) == .rejected(.unknownSession)
        )
    }

    @Test func aStuckLoopStillAnswersStatusAndLimitsTheBacklog() async throws {
        let (listener, client) = try connect()
        defer { listener.invalidate() }
        _ = try await client.send(.status)
        let unblock = mac.blockCalls()
        let stuck = Task { await service.tick() }
        try await wait { mac.blockedCalls > 0 }

        let replies = await withTaskGroup(of: ServiceReply?.self) { group in
            for _ in 0..<40 {
                group.addTask { try? await client.send(.renew(session: UUID(), sequence: 1, epoch: nil)) }
            }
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
        guard case .status(let report, _) = service.board.reply(to: Peer(role: .app, user: getuid())) else { return }
        let unblock = mac.blockCalls()
        let stuck = Task { await service.tick() }
        try await wait { mac.blockedCalls > 0 }
        await #expect(throws: ServiceConnectionFailure.timedOut) {
            try await client.send(.begin(BeginSession(policy: .standard, epoch: report.epoch)))
        }
        unblock()
        _ = await stuck.value
        // The request was carried out late, for a client that had given up. It must not stand.
        try await wait { await service.connectedApps.isEmpty }
        #expect(await service.session == nil)
    }

    /// The request goes out, but nobody accepts connections yet, as when launchd is still starting
    /// something. It arrives after a stop, through the real transport and in its real form.
    @Test func aRequestIsAsOldAsItsCommandAndNotAsItsConnection() async throws {
        let (appListener, app) = try connect()
        defer { appListener.invalidate() }
        _ = try await app.send(.status)
        let own = try TestConnection.ownRequirement()
        let anonymous = NSXPCListener.anonymous()
        let commandLine = try TestConnection.client(of: anonymous, serviceMustBe: own)
        let listener = try #require(
            ServiceListener(listener: anonymous, role: .commandLine, requirement: own, service: service)
        )
        defer { listener.invalidate() }

        let request = AdaptiveRequest(policy: .standard, madeAt: mac.clock.now())
        let delivery = Task { try await commandLine.send(.requestAdaptive(request)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(listener.activeConnections == 0, "still on its way")
        mac.advance(by: .seconds(1))
        guard case .status = try await app.send(.release(quitting: false)) else {
            Issue.record("a return to System has to be accepted")
            return
        }
        mac.advance(by: .seconds(1))
        listener.activate()
        #expect(try await delivery.value == .rejected(.superseded))
        #expect(try await app.send(.answerRequest(id: request.id, isAccepted: true)) == .rejected(.requestClosed))
        #expect(await service.session == nil)

        // The same connection, the same moment, but a command from after the stop.
        let next = AdaptiveRequest(policy: .standard, madeAt: mac.clock.now())
        #expect(try await commandLine.send(.requestAdaptive(next)) == .requestQueued(id: next.id))
        guard case .status(_, let waiting) = try await app.send(.status) else {
            Issue.record("expected a status")
            return
        }
        #expect(waiting == next, "nothing about it is lost on the way")
        guard case .began = try await app.send(.answerRequest(id: next.id, isAccepted: true)) else {
            Issue.record("a new request has to work")
            return
        }
    }

    /// Right after an update, the service of the version before may still run. It refuses everything that
    /// is not in its own words, and its reports have fewer parts.
    private final class OlderService: NSObject, NSXPCListenerDelegate, ServiceEndpoint, Sendable {
        static let version = ServiceProtocol.version - 1
        private let state = OSAllocatedUnfairLock(initialState: (releases: 0, open: 0, requests: 0))
        private let report: StatusReport

        init(report: StatusReport) { self.report = report }

        var releases: Int { state.withLock { $0.releases } }
        var requests: Int { state.withLock { $0.requests } }
        var openConnections: Int { state.withLock { $0.open } }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            state.withLock { $0.open += 1 }
            connection.exportedInterface = NSXPCInterface(with: ServiceEndpoint.self)
            connection.exportedObject = self
            connection.invalidationHandler = { [state] in state.withLock { $0.open -= 1 } }
            connection.activate()
            return true
        }

        func exchange(_ payload: Data, reply: @escaping @Sendable (Data) -> Void) {
            state.withLock { $0.requests += 1 }
            guard let request = try? JSONDecoder().decode(ServiceRequest.self, from: payload) else { return reply(Data()) }
            guard request.protocolVersion == Self.version else {
                let refusal = Rejection.incompatibleVersion(expected: Self.version, received: request.protocolVersion)
                return reply(ServiceProtocol.encode(.rejected(refusal))!)
            }
            if request.isRelease { state.withLock { $0.releases += 1 } }
            let current = ServiceProtocol.encode(.status(report, request: nil))!
            var object = try! JSONSerialization.jsonObject(with: current) as! [String: [String: Any]]
            var older = object["status"]!["_0"] as! [String: Any]
            for key in ["transitions", "coverage"] { older[key] = nil }
            object["status"]!["_0"] = older
            reply(try! JSONSerialization.data(withJSONObject: object))
        }
    }

    @Test func anOlderServiceReturnsTheFansAndDoesNothingElse() async throws {
        let older = OlderService(report: service.board.report())
        let own = try TestConnection.ownRequirement()
        let listener = NSXPCListener.anonymous()
        listener.setConnectionCodeSigningRequirement(own.text)
        listener.delegate = older
        listener.activate()
        defer { listener.invalidate() }
        let client = try TestConnection.client(of: listener, serviceMustBe: own)

        let refusal = ServiceReply.rejected(
            .incompatibleVersion(expected: OlderService.version, received: ServiceProtocol.version)
        )
        #expect(try await client.send(.status) == refusal)
        // Whoever stays connected keeps the old service alive, and it could never be replaced.
        try await wait { older.openConnections == 0 }

        // It would not know how old this is. Nobody puts it into the older words for it.
        let request = AdaptiveRequest(policy: .standard, madeAt: mac.clock.now())
        #expect(try await client.send(.requestAdaptive(request)) == refusal)
        #expect(older.requests == 2, "asked once each time")
        try await wait { older.openConnections == 0 }

        guard case .status(let report, _) = try await client.send(.release(quitting: false)) else {
            Issue.record("the old service has to return the fans")
            return
        }
        #expect(older.releases == 1)
        #expect(report.authority == .macOS)
        #expect(report.transitions.isEmpty)
        try await wait { older.openConnections == 0 }
    }

    @Test func aMissingServiceIsReportedAsSuch() async throws {
        let client = try #require(XPCServiceClient(
            machServiceName: "local.windlet.tests.nothing-here",
            requirement: TestConnection.ownRequirement()
        ))
        await #expect(throws: ServiceConnectionFailure.unreachable) { try await client.send(.status) }
    }
}
