import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// What a connected client may and may not do. Who may connect at all is tested with the XPC layer.
@Suite struct AuthorizationTests {
    private let session = SimulatedSession()
    private let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)
    /// Refused in these tests before anyone looks at the epoch.
    private let begin = ServiceCommand.begin(BeginSession(policy: .target(70), epoch: nil))

    private func rawReply(_ json: String, from peer: Peer? = nil) async -> ServiceReply {
        await session.service.handle(Data(json.utf8), from: peer ?? Peer(role: .app, user: SimulatedMac.user))
    }

    // MARK: - Roles and users

    @Test func theCommandLineCannotOwnASession() async throws {
        await session.start()
        #expect(await session.send(begin, from: commandLine) == .rejected(.notPermitted))
        let grant = try await session.begin(.target(70))
        let renewal = ServiceCommand.renew(session: grant.id, sequence: 1, epoch: await session.epoch)
        #expect(await session.send(renewal, from: commandLine) == .rejected(.notPermitted))
        #expect(
            await session.send(.update(session: grant.id, policy: .target(80), timeLimit: .keep), from: commandLine)
                == .rejected(.notPermitted)
        )
        #expect(await session.send(.answerRequest(id: UUID(), isAccepted: true), from: commandLine) == .rejected(.notPermitted))
    }

    @Test(arguments: [UInt32(0), 502, 4_294_967_294])
    func onlyTheActiveUserMayBegin(user: UInt32) async {
        await session.start()
        #expect(await session.send(begin, from: Peer(role: .app, user: user)) == .rejected(.notActiveUser))
        #expect(await session.report.session == nil)
    }

    @Test func aSessionBelongsToOneConnection() async throws {
        await session.start()
        let grant = try await session.begin(.target(70))
        // Same user, same app, even the right identifier. Still a different connection.
        let secondCopy = Peer(role: .app, user: SimulatedMac.user)
        #expect(await session.send(begin, from: secondCopy) == .rejected(.sessionExists))
        let renewal = ServiceCommand.renew(session: grant.id, sequence: 1, epoch: await session.epoch)
        #expect(await session.send(renewal, from: secondCopy) == .rejected(.unknownSession))
        #expect(
            await session.send(.update(session: grant.id, policy: .target(80), timeLimit: .keep), from: secondCopy)
                == .rejected(.unknownSession)
        )
        await session.service.peerDisconnected(secondCopy)
        #expect(await session.report.session != nil, "a stranger leaving changes nothing")
    }

    @Test func anyoneInvolvedMayReturnTheFans() async throws {
        for peer in [commandLine, Peer(role: .app, user: SimulatedMac.user), Peer(role: .commandLine, user: 0)] {
            let session = try await SimulatedSession.inControl()
            await session.send(.release(quitting: false), from: peer)
            #expect(session.mac.macOSHasFans)
        }
        let session = try await SimulatedSession.inControl()
        let outsider = Peer(role: .commandLine, user: 777)
        #expect(await session.send(.release(quitting: false), from: outsider) == .rejected(.notActiveUser))
        #expect(session.mac.modes == [1, 1])
    }

    @Test func releaseWorksWithoutAnySession() async {
        await session.start()
        guard case .status = await session.send(.release(quitting: false), from: commandLine) else {
            Issue.record("returning to System must never be an error")
            return
        }
        #expect(session.mac.writes.isEmpty)
    }

    // MARK: - Old and repeated messages

    @Test func repeatedAndOldRenewalsAreRefused() async throws {
        await session.start()
        let grant = try await session.begin(.target(70))
        let epoch = await session.epoch
        guard case .status = await session.send(.renew(session: grant.id, sequence: 5, epoch: epoch)) else {
            Issue.record("a fresh renewal should be accepted")
            return
        }
        for sequence: UInt64 in [5, 4, 0] {
            let old = ServiceCommand.renew(session: grant.id, sequence: sequence, epoch: epoch)
            #expect(await session.send(old) == .rejected(.staleSequence))
        }
    }

    @Test func commandsFromAnEndedSessionAreRefused() async throws {
        await session.start()
        let old = try await session.begin(.target(70))
        await session.send(.release(quitting: false))
        let renewal = ServiceCommand.renew(session: old.id, sequence: 1, epoch: await session.epoch)
        #expect(await session.send(renewal) == .rejected(.unknownSession))
        let new = try await session.begin(.target(72))
        #expect(new.id != old.id)
        #expect(await session.send(.update(session: old.id, policy: .target(85), timeLimit: .keep)) == .rejected(.unknownSession))
        #expect(await session.report.session?.configuredTarget == 72)
    }

    @Test func aNewSessionWaitsForTheConfirmedReturn() async throws {
        let session = try await SimulatedSession.inControl()
        await session.send(.release(quitting: false))
        #expect(await session.send(begin) == .rejected(.handoffPending))
        #expect(await session.secondsUntilSystem() != nil)
        try await session.begin(.target(70))
    }

    // MARK: - Malformed and hostile payloads

    @Test func otherProtocolVersionsAreNamedAsSuch() async {
        for version in [1, 2, 4] {
            let expected = ServiceReply.rejected(.incompatibleVersion(expected: 3, received: version))
            #expect(await rawReply(#"{"protocolVersion":\#(version),"command":{"somethingNew":{}}}"#) == expected)
            let request = ServiceRequest(.status, protocolVersion: version)
            #expect(await session.service.handle(request, from: commandLine) == expected)
        }
    }

    /// Right after an update, the old service and the new app do not understand each other. Giving the
    /// fans back is the one thing that must work anyway.
    @Test(arguments: [1, 2, 4])
    func theFansCanBeReturnedAcrossVersions(version: Int) async throws {
        let session = try await SimulatedSession.inControl()
        let earlier = session.mac.request(.target(60))
        let json = #"{"protocolVersion":\#(version),"command":{"release":{"quitting":false}}}"#
        guard case .status(let report, _) = await session.service.handle(Data(json.utf8), from: commandLine) else {
            Issue.record("expected the fans to be returned")
            return
        }
        #expect(report.authority == .returning)
        #expect(session.mac.macOSHasFans)
        // Only that. Nothing else gets through with it.
        let start = #"{"protocolVersion":\#(version),"command":{"begin":{"_0":{}},"release":{"quitting":false}}}"#
        #expect(
            await session.service.handle(Data(start.utf8), from: session.app)
                == .rejected(.incompatibleVersion(expected: 3, received: version))
        )
        // It is as final as any other stop.
        #expect(await session.send(.requestAdaptive(earlier), from: commandLine) == .rejected(.superseded))
    }

    /// Without the time it was made nobody can tell whether a request came before a stop. Version 2 did not
    /// have that yet, so a tool from before an update cannot start anything.
    @Test func aRequestHasToSayWhenItWasMade() async throws {
        await session.start()
        let encoded = try #require(ServiceProtocol.encode(ServiceRequest(.requestAdaptive(session.mac.request(.target(70))))))
        func reply(version: Int = 3, _ change: (inout [String: Any]) -> Void = { _ in }) async throws -> ServiceReply {
            var message = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            var command = try #require(message["command"] as? [String: [String: [String: Any]]])
            change(&command["requestAdaptive"]!["_0"]!)
            (message["protocolVersion"], message["command"]) = (version, command)
            return await session.service.handle(try JSONSerialization.data(withJSONObject: message), from: commandLine)
        }
        let otherVersion = ServiceReply.rejected(.incompatibleVersion(expected: 3, received: 2))
        for useless: Any? in [nil, NSNull(), 12.5, "now", [String: Any](), ["offset": [1]], ["offset": "soon"]] {
            #expect(try await reply { $0["madeAt"] = useless } == .rejected(.malformed))
            #expect(try await reply(version: 2) { $0["madeAt"] = useless } == otherVersion)
        }
        #expect(try await reply(version: 2) == otherVersion)
        // The ends of the range must not make the service calculate itself to death.
        #expect(try await reply { $0["madeAt"] = ["offset": [Int64.max, UInt64.max] as [Any]] } == .rejected(.malformed))
        #expect(try await reply { $0["madeAt"] = ["offset": [Int64.min, 0] as [Any]] } == .rejected(.superseded))
        guard case .requestQueued = try await reply() else {
            Issue.record("the examples must differ from a valid request only in the time")
            return
        }
    }

    /// The report of an earlier version has fewer parts.
    @Test func reportsOfAnEarlierServiceCanBeRead() async throws {
        await session.start()
        let current = try JSONEncoder().encode(await session.report)
        var object = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
        for key in ["transitions", "coverage", "epoch"] { object[key] = nil }
        let report = try JSONDecoder().decode(StatusReport.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(report.transitions.isEmpty)
        #expect(report.authority == .macOS)
    }

    @Test(arguments: [
        "", "null", "[]", "{}", "{\"protocolVersion\":3}", "not json", "{\"protocolVersion\":3,\"command\":{}}",
        #"{"protocolVersion":3,"command":{"setFanSpeed":{"rpm":9999}}}"#,
        #"{"protocolVersion":3,"command":{"write":{"key":"F0Tg","value":0}}}"#,
        #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":20,"style":"balanced","runsOnBattery":false},"isSupervised":false}}}}"#,
        #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":85.1,"style":"balanced","runsOnBattery":false},"isSupervised":false}}}}"#,
        #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":1e999,"style":"balanced","runsOnBattery":false},"isSupervised":false}}}}"#,
        #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":"NaN","style":"balanced","runsOnBattery":false},"isSupervised":false}}}}"#,
        #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":70,"style":"turbo","runsOnBattery":false},"isSupervised":false}}}}"#,
    ])
    func malformedRequestsAreRefused(json: String) async {
        await session.start()
        #expect(await rawReply(json) == .rejected(.malformed))
        #expect(await session.report.session == nil)
    }

    @Test func aWellFormedRequestIsAcceptedInTheSameFormat() async throws {
        await session.start()
        let epoch = try #require(await session.epoch)
        let json = #"{"protocolVersion":3,"command":{"begin":{"_0":{"policy":{"targetCelsius":70,"style":"quiet","runsOnBattery":false},"isSupervised":false,"epoch":\#(epoch)}}}}"#
        guard case .began(_, let report) = await rawReply(json) else {
            Issue.record("the malformed examples must differ from a valid request only in their flaw")
            return
        }
        #expect(report.session?.configuredTarget == 70)
        #expect(report.session?.style == .quiet)
    }

    @Test func oversizedRequestsAreNotEvenDecoded() async {
        let padding = String(repeating: " ", count: ServiceProtocol.maximumRequestBytes)
        #expect(await rawReply(#"{"protocolVersion":3,"command":{"status":{}}}"# + padding) == .rejected(.malformed))
    }

    @Test(arguments: [0, -1, 59.9, 86_401, Double.infinity, -Double.infinity, Double.nan])
    func timeLimitsOutsideTheRangeAreRefused(seconds: Double) async {
        await session.start()
        let request = BeginSession(policy: .target(70), timeLimit: seconds, epoch: await session.epoch)
        #expect(await session.send(.begin(request)) == .rejected(.invalidTimeLimit))
        let forwarded = session.mac.request(.target(70), timeLimit: seconds)
        #expect(await session.send(.requestAdaptive(forwarded), from: commandLine) == .rejected(.invalidTimeLimit))
    }

    // MARK: - Supervised validation builds

    @Test func supervisedBuildsNeedAnOperatorAndEndByThemselves() async throws {
        let supervised = SimulatedSession(supervisedLimit: .seconds(1800))
        await supervised.start()
        #expect(await supervised.send(begin) == .rejected(.supervisionRequired))
        let grant = try await supervised.begin(.target(70), timeLimit: 24 * 3600)
        #expect(await supervised.report.session?.secondsRemaining == 1800)
        supervised.mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await supervised.run(for: .seconds(60)) { $0.authority == .windlet })
        for change in [TimeLimitChange.remove, .set(24 * 3600), .keep] {
            await supervised.send(.update(session: grant.id, policy: .target(70), timeLimit: change))
            #expect(try #require(await supervised.report.session?.secondsRemaining) < 1800, "it cannot be extended")
        }
        #expect(await supervised.run(for: .seconds(1801)) { $0.session == nil })
        #expect(await supervised.releaseReasons == [.timeLimit])
    }

    // MARK: - Command line requests

    @Test func aRequestNeedsARunningApp() async {
        await session.service.start()
        let first = session.mac.request(.target(70))
        #expect(await session.send(.requestAdaptive(first), from: commandLine) == .rejected(.appNotRunning))
        // Another user's app does not count.
        await session.service.peerConnected(Peer(role: .app, user: 502))
        let second = session.mac.request(.target(70))
        #expect(await session.send(.requestAdaptive(second), from: commandLine) == .rejected(.appNotRunning))
    }

    @Test func aRequestReachesOnlyTheAppOfTheSameUser() async throws {
        await session.start()
        let request = session.mac.request(.target(68), timeLimit: 7200)
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .requestQueued(id: request.id))
        #expect(await session.report.session == nil, "a request starts nothing by itself")

        func pending(for peer: Peer) async -> AdaptiveRequest? {
            if case .status(_, let request) = await session.send(.status, from: peer) { request } else { nil }
        }
        #expect(await pending(for: Peer(role: .app, user: 502)) == nil)
        #expect(await pending(for: commandLine) == nil)
        #expect(await pending(for: session.app) == request)
        #expect(await session.send(.requestOutcome(id: request.id), from: commandLine) == .requestOutcome(.waiting))

        let second = session.mac.request(.target(80))
        #expect(await session.send(.requestAdaptive(second), from: commandLine) == .rejected(.requestPending))
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .rejected(.requestPending))

        let accept = ServiceCommand.answerRequest(id: request.id, isAccepted: true)
        #expect(await session.send(accept, from: Peer(role: .app, user: 502)) == .rejected(.requestClosed))
        guard case .began(_, let report) = await session.send(accept) else {
            Issue.record("a yes should start what was asked for")
            return
        }
        #expect(report.session?.configuredTarget == 68)
        #expect(report.session?.secondsRemaining == 7200)
        #expect(await session.send(.requestOutcome(id: request.id), from: commandLine) == .requestOutcome(.accepted))
        #expect(await pending(for: session.app) == nil, "answered once")
        #expect(await session.send(.answerRequest(id: request.id, isAccepted: false)) == .rejected(.requestClosed))

        let otherUser = Peer(role: .commandLine, user: 502)
        #expect(await session.send(.requestOutcome(id: request.id), from: otherUser) == .rejected(.requestClosed))
        #expect(await session.send(.requestOutcome(id: request.id)) == .rejected(.notPermitted))
    }

    @Test func anUnansweredRequestExpires() async throws {
        await session.start()
        let request = session.mac.request(.target(70))
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .requestQueued(id: request.id))
        session.mac.advance(by: .seconds(11))
        #expect(await session.send(.answerRequest(id: request.id, isAccepted: true)) == .rejected(.requestClosed))
        #expect(await session.report.session == nil, "refused, so nothing may have started")
        #expect(await session.send(.requestOutcome(id: request.id), from: commandLine) == .requestOutcome(.expired))
    }

    // MARK: - Settings changes

    @Test func aChangedTargetTakesEffectWithoutAJump() async throws {
        let session = SimulatedSession()
        await session.start()
        let grant = try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 76, gpu: 60)
        await session.run(for: .seconds(60)) { $0.phase == .active }
        let before = session.mac.targets[0]
        await session.send(.update(session: grant.id, policy: .target(80), timeLimit: .set(3600)))
        await session.run(for: .seconds(4))
        #expect(await session.report.session?.secondsRemaining == 3596)
        await session.send(.update(session: grant.id, policy: .target(80), timeLimit: .remove))
        #expect(await session.report.session?.secondsRemaining == nil)
        #expect(await session.report.authority == .windlet, "changes do not interrupt control")
        #expect(await session.report.session?.configuredTarget == 80)
        #expect(await session.report.session?.effectiveTarget == 80)
        #expect(abs(session.mac.targets[0] - before) < 300)
    }
}
