import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Once the service has accepted a return to System, nothing that was asked for earlier can start
/// Adaptive again: not a waiting request, not one the app already has in hand, and no message that is
/// still on its way.
@Suite struct StopTests {
    private let session = SimulatedSession()
    private let commandLine = Peer(role: .commandLine, user: SimulatedMac.user)

    /// Hot enough for a takeover within seconds, if only somebody were allowed to.
    private func startHot() async {
        await session.start()
        session.mac.setTemperatures(cpu: 97, gpu: 60)
    }

    private func queue(_ target: Double = 70, timeLimit: Double? = nil) async -> AdaptiveRequest {
        let request = session.mac.request(.target(target), timeLimit: timeLimit)
        #expect(await deliver(request) == .requestQueued(id: request.id))
        return request
    }

    private func deliver(_ request: AdaptiveRequest) async -> ServiceReply {
        await session.send(.requestAdaptive(request), from: commandLine)
    }

    /// What the app reads when it asks how things are.
    private func pending() async -> AdaptiveRequest? {
        if case .status(_, let request) = await session.send(.status) { request } else { nil }
    }

    private func outcome(of request: AdaptiveRequest) async -> AdaptiveRequest.Outcome? {
        guard case .requestOutcome(let outcome) = await session.send(.requestOutcome(id: request.id), from: commandLine)
        else { return nil }
        return outcome
    }

    private func accept(_ request: AdaptiveRequest, from app: Peer? = nil) async -> ServiceReply {
        await session.send(.answerRequest(id: request.id, isAccepted: true), from: app)
    }

    /// The heat stays. If anything could still start, it would show within two minutes.
    private func expectNothingStarts(_ comment: Comment = "") async {
        #expect(await session.report.session == nil, comment)
        let writes = session.mac.writes.count
        await session.run(for: .seconds(120))
        #expect(await session.takeoverCount == 0, comment)
        #expect(session.mac.writes.count == writes, comment)
    }

    /// The same heat and a new request do lead to a takeover. So the tests above it mean something.
    private func expectANewRequestWorks() async throws {
        let request = await queue(72)
        #expect(await pending() == request)
        guard case .began(let grant, let report) = await accept(request) else {
            Issue.record("a new request has to work")
            return
        }
        #expect(report.session?.configuredTarget == 72)
        await session.keep(grant)
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
    }

    // MARK: - Requests from the command line

    enum Stop: CaseIterable {
        case fromTheApp, fromTheCommandLine, byQuitting

        var command: ServiceCommand { .release(quitting: self == .byQuitting) }
    }

    private func perform(_ stop: Stop) async {
        guard case .status(let report, _) = await session.send(
            stop.command, from: stop == .fromTheCommandLine ? commandLine : nil
        ) else {
            Issue.record("the return to System has to be accepted")
            return
        }
        #expect(report.session == nil)
    }

    @Test(arguments: Stop.allCases)
    func aWaitingRequestIsGoneAfterAStop(stop: Stop) async throws {
        await startHot()
        let request = await queue()
        await perform(stop)
        #expect(await pending() == nil, "the app never gets to see it")
        #expect(await outcome(of: request) == .cancelled)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// The app has read the request, then comes the stop, then the app says yes.
    @Test(arguments: Stop.allCases)
    func aYesAfterTheStopIsTooLate(stop: Stop) async throws {
        await startHot()
        let request = await queue()
        #expect(await pending() == request, "delivered")
        await perform(stop)
        #expect(await accept(request) == .rejected(.requestClosed))
        #expect(await outcome(of: request) == .cancelled)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// The other order: the app says yes first. The stop then ends what has just begun.
    @Test(arguments: Stop.allCases)
    func aStopAfterTheYesEndsTheSession(stop: Stop) async throws {
        await startHot()
        let request = await queue()
        guard case .began(let grant, _) = await accept(request) else {
            Issue.record("expected a session")
            return
        }
        await perform(stop)
        #expect(await outcome(of: request) == .accepted, "it was carried out, and then ended")
        // The app has not heard of the stop yet and goes on.
        let renewal = ServiceCommand.renew(session: grant.id, sequence: 1, epoch: await session.epoch)
        #expect(await session.send(renewal) == .rejected(.unknownSession))
        let update = ServiceCommand.update(session: grant.id, policy: .target(60), timeLimit: .keep)
        #expect(await session.send(update) == .rejected(.unknownSession))
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    @Test func aStopDuringControlAlsoCancelsAWaitingChange() async throws {
        let session = try await SimulatedSession.inControl(cpu: 97)
        let request = session.mac.request(.target(60))
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .requestQueued(id: request.id))
        await session.send(.release(quitting: false))
        #expect(await session.send(.answerRequest(id: request.id, isAccepted: true)) == .rejected(.requestClosed))
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        await session.run(for: .seconds(120))
        #expect(await session.takeoverCount == 1)
    }

    @Test func aRequestCountsOnlyOnce() async throws {
        await startHot()
        let request = await queue(70, timeLimit: 60)
        guard case .began = await accept(request) else {
            Issue.record("expected a session")
            return
        }
        #expect(await accept(request) == .rejected(.requestClosed), "a second yes changes nothing")
        // The command line sends the same request once more, as if the first one had been lost.
        #expect(await deliver(request) == .rejected(.requestClosed))
        await perform(.fromTheCommandLine)
        #expect(await deliver(request) == .rejected(.requestClosed))
        #expect(await accept(request) == .rejected(.requestClosed))
        await expectNothingStarts()
    }

    @Test func anExpiredRequestStartsNothing() async throws {
        await startHot()
        let request = await queue()
        #expect(await pending() == request)
        session.mac.advance(by: .seconds(10))
        #expect(await accept(request) == .rejected(.requestClosed))
        #expect(await outcome(of: request) == .expired)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    @Test func theLifetimeOfARequestIsExact() async throws {
        await startHot()
        let request = await queue()
        session.mac.advance(by: .seconds(9.999))
        guard case .began = await accept(request) else {
            Issue.record("one millisecond before the end it still counts")
            return
        }
    }

    // MARK: - Requests that were on their way

    /// Someone types `windlet adaptive`, then something else happens. Whether the service got the request
    /// before or after that must make no difference: it was made before.
    @Test(arguments: SettlingEvent.allCases, [true, false])
    func aRequestFromBeforeDoesNotCount(event: SettlingEvent, isDeliveredInTime: Bool) async throws {
        await startHot()
        let request = session.mac.request(.target(66))
        if isDeliveredInTime { #expect(await deliver(request) == .requestQueued(id: request.id)) }
        await session.happen(event)
        if !isDeliveredInTime {
            #expect(await deliver(request) == .rejected(.superseded))
            #expect(await deliver(request) == .rejected(.superseded), "trying again does not help")
        }
        #expect(await pending() == nil, "the app does not hear of it")
        #expect(await accept(request) == .rejected(.requestClosed))
        await expectNothingStarts("\(event)")
        try await expectANewRequestWorks()
    }

    /// Control was on, someone asked for another target, and by the time that arrives, the session it was
    /// meant for is over and there is a new one.
    @Test func anOldRequestDoesNotChangeANewSession() async throws {
        let session = try await SimulatedSession.inControl(cpu: 97)
        let request = session.mac.request(.target(60), timeLimit: 60)
        await session.send(.release(quitting: false))
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        let grant = try await session.begin(.target(84))
        let writes = session.mac.writes.count
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .rejected(.superseded))
        #expect(await session.send(.answerRequest(id: request.id, isAccepted: true)) == .rejected(.requestClosed))
        #expect(session.mac.writes.count == writes)
        #expect(await session.service.session?.id == grant.id)
        #expect(await session.report.session?.configuredTarget == 84)
        #expect(await session.report.session?.secondsRemaining == nil)
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet }, "the new one works as usual")
    }

    /// Nobody asks for System here. But whoever starts a session in the app has the newer wish.
    @Test(arguments: [true, false])
    func aRequestFromBeforeASessionDoesNotChangeIt(isDeliveredInTime: Bool) async throws {
        await session.start()
        let request = session.mac.request(.target(60))
        if isDeliveredInTime { #expect(await deliver(request) == .requestQueued(id: request.id)) }
        let grant = try await session.begin(.target(84))
        if !isDeliveredInTime { #expect(await deliver(request) == .rejected(.superseded)) }
        #expect(await pending() == nil)
        #expect(await accept(request) == .rejected(.requestClosed))
        #expect(await session.service.session?.id == grant.id)
        #expect(await session.report.session?.configuredTarget == 84)
    }

    /// The request was made to change a session. That one runs out by itself, and the request must not
    /// begin another in its place.
    @Test(arguments: [true, false])
    func aRequestEndsWithTheSessionItWasMadeIn(isDeliveredInTime: Bool) async throws {
        await session.start()
        try await session.begin(.target(84), timeLimit: 60)
        await session.run(for: .seconds(56))
        let request = session.mac.request(.target(60))
        if isDeliveredInTime { #expect(await deliver(request) == .requestQueued(id: request.id)) }
        await session.run(for: .seconds(5))
        #expect(await session.report.session == nil, "the time is up")
        if !isDeliveredInTime { #expect(await deliver(request) == .rejected(.superseded)) }
        #expect(await pending() == nil)
        #expect(await accept(request) == .rejected(.requestClosed))
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// Two commands, and the second one is faster. If the first still counted, the older wish would win.
    @Test(arguments: [true, false])
    func aRequestDoesNotCountAfterANewerOne(isAccepted: Bool) async throws {
        await session.start()
        // With a session a yes changes it. Beginning one would settle all earlier requests anyway.
        try await session.begin(.target(75))
        let first = session.mac.request(.target(60))
        let second = await queue(80)
        #expect(await deliver(first) == .rejected(.superseded), "while the newer one waits")
        await session.send(.answerRequest(id: second.id, isAccepted: isAccepted))
        #expect(await deliver(first) == .rejected(.superseded), "after it was answered")
        #expect(await pending() == nil)
        #expect(await outcome(of: second) == (isAccepted ? .accepted : .declined))
        #expect(await session.report.session?.configuredTarget == (isAccepted ? 80 : 75))
    }

    /// An old message comes back after another request. The service remembers only the last one, so it has
    /// to know by other means that the older one has had its turn.
    @Test func anOldRequestDoesNotComeBackAfterAnother() async throws {
        await session.start()
        try await session.begin(.target(75))
        var requests: [AdaptiveRequest] = []
        for target in [60.0, 80] {
            requests.append(await queue(target))
            await session.send(.answerRequest(id: requests.last!.id, isAccepted: true))
            #expect(await session.report.session?.configuredTarget == target)
        }
        #expect(await deliver(requests[0]) == .rejected(.superseded))
        #expect(await deliver(requests[1]) == .rejected(.requestClosed))
        #expect(await pending() == nil)
        #expect(await session.report.session?.configuredTarget == 80)
    }

    /// Whoever was told no has to ask again. The same message must not turn into a yes later on.
    @Test func aRefusedRequestIsUsedUp() async throws {
        await session.service.start()
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        let request = session.mac.request(.target(70))
        #expect(await deliver(request) == .rejected(.appNotRunning))
        await session.service.peerConnected(session.app)
        #expect(await deliver(request) == .rejected(.superseded))
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// Ten seconds from the command, no matter how much of that the request spent on its way.
    @Test func theLifetimeBeginsWithTheCommand() async throws {
        await startHot()
        let late = session.mac.request(.target(70))
        session.mac.advance(by: .seconds(10))
        #expect(await deliver(late) == .rejected(.requestExpired))

        let slow = session.mac.request(.target(70))
        session.mac.advance(by: .seconds(9))
        #expect(await deliver(slow) == .requestQueued(id: slow.id))
        session.mac.advance(by: .seconds(1))
        #expect(await accept(slow) == .rejected(.requestClosed))
        #expect(await outcome(of: slow) == .expired)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// At the very same moment nobody can tell what came first, so the request does not count.
    @Test func theSameMomentCountsAsBefore() async {
        await startHot()
        await perform(.fromTheApp)
        let stop = await session.service.requestsSettledAt
        #expect(await deliver(AdaptiveRequest(policy: .standard, madeAt: stop)) == .rejected(.superseded))
        let next = AdaptiveRequest(policy: .standard, madeAt: stop + .nanoseconds(1))
        #expect(await deliver(next) == .requestQueued(id: next.id))
    }

    /// Such times come from another clock, or from somewhere else entirely. They prove nothing, and they
    /// must neither break anything nor get in the way of the next request.
    @Test func impossibleTimesDoNotCount() async throws {
        await startHot()
        let now = session.mac.clock.now()
        let highest = Duration(secondsComponent: .max, attosecondsComponent: 0)
        for later in [now + .nanoseconds(1), now + .seconds(3600), MonotonicInstant(highest)] {
            #expect(await deliver(AdaptiveRequest(policy: .standard, madeAt: later)) == .rejected(.malformed))
        }
        let lowest = Duration(secondsComponent: .min, attosecondsComponent: 0)
        for earlier in [MonotonicInstant(.zero), .seconds(-1), MonotonicInstant(lowest)] {
            #expect(await deliver(AdaptiveRequest(policy: .standard, madeAt: earlier)) == .rejected(.superseded))
        }
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    // MARK: - People and connections

    /// Someone else signs in and leaves again. The request was made in another situation.
    @Test func aChangeOfUserCancelsTheRequest() async throws {
        await startHot()
        let request = await queue()
        #expect(await pending() == request)
        session.mac.setConditions { $0.activeUser = 502 }
        await session.run(for: .seconds(3))
        session.mac.setConditions { $0.activeUser = SimulatedMac.user }
        #expect(await accept(request) == .rejected(.requestClosed))
        #expect(await outcome(of: request) == .cancelled)
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    /// Somebody else was at the screen when this was asked for. No cycle has noticed yet that they are gone.
    @Test func aChangeOfUserCountsRightAway() async throws {
        await startHot()
        session.mac.setConditions { $0.activeUser = 502 }
        await session.run(for: .seconds(3))
        let request = session.mac.request(.target(70))
        #expect(await deliver(request) == .rejected(.notActiveUser))
        session.mac.setConditions { $0.activeUser = SimulatedMac.user }
        #expect(await deliver(request) == .rejected(.superseded))
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    @Test func nobodyElseCanSayYes() async throws {
        await startHot()
        let request = await queue()
        #expect(await accept(request, from: Peer(role: .app, user: 502)) == .rejected(.requestClosed))
        #expect(await accept(request, from: commandLine) == .rejected(.notPermitted))
        session.mac.setConditions { $0.activeUser = 502 }
        // The user has changed, but no cycle has noticed yet.
        #expect(await accept(request) == .rejected(.requestClosed))
        #expect(await session.report.session == nil)
    }

    /// Two copies of the app run. The one without the session cannot change it by saying yes.
    @Test func onlyTheOwnerCanChangeItsSession() async throws {
        await session.start()
        try await session.begin(.target(80))
        let other = Peer(role: .app, user: SimulatedMac.user)
        await session.service.peerConnected(other)
        let request = await queue(60)
        #expect(await accept(request, from: other) == .rejected(.sessionExists))
        #expect(await outcome(of: request) == .refused(.sessionExists))
        #expect(await session.report.session?.configuredTarget == 80)
    }

    @Test func aRequestLeavesWithWhoeverMadeIt() async throws {
        await startHot()
        let request = await queue()
        await session.service.peerDisconnected(commandLine)
        #expect(await accept(request) == .rejected(.requestClosed))
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    @Test func aRequestDoesNotWaitForTheNextApp() async throws {
        await startHot()
        let request = await queue()
        await session.crashApp()
        #expect(await outcome(of: request) == .cancelled)
        await session.launchApp()
        #expect(await pending() == nil)
        #expect(await accept(request) == .rejected(.requestClosed))
        await expectNothingStarts()
        try await expectANewRequestWorks()
    }

    // MARK: - The button in the app

    /// Someone presses Start, someone else runs `windlet system`, and the first message arrives last.
    @Test func aStartFromBeforeTheStopComesTooLate() async throws {
        await startHot()
        let epoch = await session.epoch
        await perform(.fromTheCommandLine)
        #expect(await session.send(.begin(BeginSession(policy: .target(70), epoch: epoch))) == .rejected(.superseded))
        #expect(await session.send(.begin(BeginSession(policy: .target(70), epoch: nil))) == .rejected(.superseded))
        await expectNothingStarts()
        try await session.begin(.target(70))
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet }, "a new start works")
    }

    @Test func aNewInstanceDoesNotKnowOldMessages() async throws {
        await startHot()
        let epoch = await session.epoch
        await session.restartService()
        #expect(await session.send(.begin(BeginSession(policy: .target(70), epoch: epoch))) == .rejected(.superseded))
        await expectNothingStarts()
    }

    // MARK: - Validation builds

    /// Someone has to confirm in the app that they are present. No request from outside replaces that.
    @Test func noRequestStartsAValidationBuild() async throws {
        let session = SimulatedSession(supervisedLimit: .seconds(1800))
        await session.start()
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        let request = session.mac.request(.target(70))
        #expect(await session.send(.requestAdaptive(request), from: commandLine) == .rejected(.supervisionRequired))
        #expect(await session.send(.answerRequest(id: request.id, isAccepted: true)) == .rejected(.requestClosed))
        await session.run(for: .seconds(60))
        #expect(session.mac.writes.isEmpty)
    }

    // MARK: - Truthful answers

    /// The answer to a stop describes the fans as they are, not as they were at the last cycle.
    @Test func theAnswerToAStopIsFresh() async throws {
        await session.start()
        await session.run(for: .seconds(4))
        #expect(await session.report.authority == .macOS)
        session.mac.takeFansElsewhere(rpm: 3000)
        guard case .status(let report, _) = await session.send(.release(quitting: false), from: commandLine) else {
            Issue.record("expected an answer")
            return
        }
        #expect(report.authority == .otherController)
        #expect(session.mac.writes.isEmpty)
    }

    @Test func anUnreadableMacDoesNotCountAsReturned() async throws {
        await session.start()
        try await session.begin(.target(70))
        await session.run(for: .seconds(4))
        session.mac.configure { $0.isUnreachable = true }
        guard case .status(let report, _) = await session.send(.release(quitting: false), from: commandLine) else {
            Issue.record("expected an answer")
            return
        }
        #expect(report.authority == .unknown)
        #expect(report.lastRelease?.isConfirmed == false)
    }
}
