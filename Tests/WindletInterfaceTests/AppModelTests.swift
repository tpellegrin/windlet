import Foundation
import Testing
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService
@testable import WindletSimulation

/// The app model against the production service on a simulated Mac.
@MainActor
@Suite struct AppModelTests {
    // MARK: - Starting

    @Test func openingTheAppStartsNothing() async {
        let rig = Rig()
        rig.mac.setTemperatures(cpu: 98, gpu: 95)
        await rig.start()
        await rig.run(for: 60)
        #expect(rig.model.session == nil)
        #expect(!rig.model.canReturn)
        #expect(rig.model.presentation.title == "System")
        #expect(rig.mac.writes.isEmpty)
        #expect(rig.setup.calls.isEmpty, "the fan service is set up only on request")
    }

    @Test func aSessionLastsUntilItIsEnded() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        await rig.run(for: 120)
        #expect(rig.model.report.authority == .windlet)
        #expect(rig.model.canReturn)

        await rig.model.returnToSystem()
        #expect(rig.model.presentation.title != "System", "not before the fans confirm it")
        #expect(await rig.run(for: 3) { $0.presentation.title == "System" })
        #expect(rig.macOSHasFans)
        #expect(!rig.model.canReturn)
    }

    @Test func aRefusalIsExplained() async {
        let rig = Rig(.signed)
        await rig.start()
        rig.mac.setLegacyControllerRunning(true)
        rig.mac.setConditions { $0.activeUser = nil }
        await rig.model.startAdaptive()
        #expect(rig.model.session == nil)
        #expect(rig.model.notice?.contains("user at the screen") == true)
    }

    // MARK: - Proof of life

    @Test func aHungAppLosesTheFans() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        await rig.runWithoutApp(for: 12)
        #expect(rig.macOSHasFans)
        await rig.run(for: 1)
        #expect(rig.model.session == nil)
        #expect(rig.model.presentation.text.contains("stopped responding"))
    }

    @Test func theFansComeBackEvenIfTheRequestGetsLost() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        rig.wire.failure = .timedOut
        await rig.model.returnToSystem()
        #expect(rig.model.session == nil)
        #expect(rig.model.presentation.title == "Stop not confirmed")
        #expect(rig.model.presentation.text.contains("within ten seconds"))
        #expect(rig.model.canReturn, "the button stays while nobody knows")
        await rig.run(for: 12)
        #expect(rig.macOSHasFans)
        #expect(rig.model.presentation.title == "Stop not confirmed", "nobody has said so yet")
        rig.wire.failure = nil
        await rig.run(for: 1)
        #expect(rig.model.presentation.title == "System")
    }

    /// The person chooses System while the answer to "Start" is still on its way.
    @Test func aLateGrantDoesNotBringASessionBack() async {
        let rig = Rig()
        await rig.start()
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        rig.wire.beforeDelivery = { command in
            guard case .begin = command else { return }
            rig.wire.beforeDelivery = nil
            await rig.model.returnToSystem()
        }
        await rig.model.startAdaptive()
        #expect(rig.model.session == nil)
        await rig.run(for: 30)
        #expect(rig.model.report.session == nil)
        #expect(rig.mac.writes.isEmpty)
    }

    /// Someone presses Start, and while that is on its way, someone runs `windlet system`.
    @Test func aStartThatAStopHasOvertakenIsNotRepeated() async {
        let rig = Rig()
        await rig.start()
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        let client = commandLine(rig)
        var starts = 0
        rig.wire.beforeHandling = { command in
            guard case .begin = command else { return }
            starts += 1
            if starts == 1 { _ = try? await client.send(.release(quitting: false)) }
        }
        await rig.model.startAdaptive()
        #expect(rig.model.session == nil)
        #expect(rig.model.notice == Rejection.superseded.summary)
        // The app knows the new epoch by now. Starting again is still up to the person.
        await rig.run(for: 60)
        #expect(starts == 1)
        #expect(await rig.service.session == nil)
        #expect(rig.mac.writes.isEmpty)
        await rig.takeOver()
        #expect(starts == 2)
        #expect(rig.model.report.authority == .windlet)
    }

    /// An answer that was overtaken by a newer one describes the past.
    @Test func lateAnswersAreIgnored() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        var isDelayed = false
        rig.wire.beforeDelivery = { command in
            guard case .renew = command, !isDelayed else { return }
            isDelayed = true
            await rig.model.returnToSystem()
        }
        await rig.model.refresh()
        #expect(isDelayed)
        #expect(rig.model.session == nil)
        #expect(rig.model.report.authority == .returning, "not the report from before the release")
    }

    // MARK: - A stop without an answer

    /// Adaptive waits for heat, so macOS has the fans. Then the request to end it gets lost.
    private func lostStop() async -> Rig {
        let rig = Rig(.signed)
        await rig.start()
        rig.mac.setTemperatures(cpu: 60, gpu: 50)
        await rig.model.startAdaptive()
        await rig.run(for: 4)
        rig.wire.failure = .timedOut
        await rig.model.returnToSystem()
        return rig
    }

    /// The fans look perfectly fine here. That says nothing about the session.
    @Test func fansInSystemDoNotProveThatAdaptiveEnded() async {
        let rig = await lostStop()
        await rig.run(for: 4)
        #expect(await rig.service.session != nil, "the dangerous state: nobody ended it")
        #expect(rig.model.report.authority == .macOS)

        #expect(rig.model.presentation.title == "Stop not confirmed")
        #expect(rig.model.presentation.text.contains("Right now: macOS controls the fans."))
        #expect(rig.model.presentation.tone == .fault)
        #expect(rig.model.presentation.returnTitle == "Try Again")
        #expect(rig.model.presentation.action == nil)
        #expect(rig.model.canReturn)
        await rig.model.startAdaptive()
        #expect(rig.model.session == nil, "nothing new before the old one is over")
    }

    @Test func theAppRepeatsALostStopByItself() async {
        let rig = await lostStop()
        rig.wire.failure = nil
        #expect(await rig.service.session != nil)
        await rig.model.refresh()
        #expect(await rig.service.session == nil)
        #expect(rig.model.presentation.title == "System")
        #expect(!rig.model.canReturn)
    }

    @Test func quittingAfterALostStopIsNotConfirmed() async {
        let rig = await lostStop()
        #expect(await rig.service.session != nil)
        #expect(await !rig.model.prepareToQuit())
        #expect(rig.model.presentation.title == "Stop not confirmed")
    }

    @Test func quittingKeepsAskingForAWhile() async {
        let rig = await lostStop()
        var attempts = 0
        rig.wire.beforeHandling = { command in
            guard case .release = command else { return }
            attempts += 1
            if attempts == 4 { rig.wire.failure = nil }
        }
        #expect(await rig.model.prepareToQuit())
        #expect(attempts == 4)
        #expect(await rig.service.session == nil)
    }

    @Test func theServiceStaysAfterALostStop() async {
        let rig = await lostStop()
        #expect(await rig.service.session != nil)
        await rig.model.removeService()
        #expect(rig.setup.calls.isEmpty)
        #expect(rig.model.notice?.contains("Login Items") == true, "and there is a way out")
    }

    // MARK: - Sleep

    /// A hot Mac wakes up and the app does not. Only its first new sign of life brings Adaptive back.
    @Test func afterSleepTheAppHasToReportBack() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        let session = rig.model.session?.id
        await rig.sleep(for: 3600)
        #expect(rig.macOSHasFans)
        let writes = rig.mac.writes.count
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        await rig.runWithoutApp(for: 8)
        #expect(rig.mac.writes.count == writes)

        await rig.model.refresh()
        #expect(rig.model.session?.id == session, "the session goes on")
        #expect(await rig.run(for: 10) { $0.report.authority == .windlet })
    }

    // MARK: - Losing the service

    /// Right after an update the service of the version before may still be running.
    @Test func aServiceOfAnotherVersionIsExplained() async {
        let rig = Rig(.signed)
        await rig.start()
        rig.wire.refusal = .incompatibleVersion(expected: 1, received: 2)
        await rig.run(for: 2)
        #expect(rig.model.report.source == .directReadOnly)
        #expect(rig.model.presentation.title == "System")
        #expect(rig.model.presentation.text.contains("do not match"))
        #expect(rig.model.presentation.action == nil)
        rig.wire.refusal = nil
        await rig.run(for: 2)
        #expect(rig.model.presentation.action == .startAdaptive)
    }

    @Test func aLostServiceIsNotMistakenForSystem() async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        rig.wire.failure = .unreachable
        await rig.model.refresh()
        #expect(rig.model.session == nil)
        #expect(rig.model.presentation.title == "Return not confirmed")
        #expect(rig.model.canReturn)

        // The service notices the silence and lets go. The app sees that in the fans themselves.
        await rig.run(for: 12)
        #expect(rig.macOSHasFans)
        #expect(rig.model.report.authority == .macOS)
        #expect(rig.model.presentation.tag == "Monitoring only")
    }

    @Test func withoutAnyReadingNothingIsClaimed() async {
        let rig = Rig()
        await rig.start()
        rig.wire.failure = .unreachable
        await rig.model.refresh()
        #expect(rig.model.presentation.title == "Unavailable")
        #expect(!rig.model.presentation.text.contains("macOS controls"))
    }

    // MARK: - Requests from the command line

    private func commandLine(_ rig: Rig) -> LocalServiceClient {
        LocalServiceClient(service: rig.service, peer: Peer(role: .commandLine, user: SimulatedMac.user))
    }

    private func outcome(of request: AdaptiveRequest, _ client: LocalServiceClient) async -> AdaptiveRequest.Outcome? {
        guard case .requestOutcome(let outcome)? = try? await client.send(.requestOutcome(id: request.id)) else {
            return nil
        }
        return outcome
    }

    private func request(_ rig: Rig, target: Double, timeLimit: Double?) async -> AdaptiveRequest.Outcome? {
        let client = commandLine(rig)
        let request = AdaptiveRequest(
            policy: try! AdaptivePolicy(targetCelsius: target), timeLimit: timeLimit, madeAt: rig.mac.clock.now()
        )
        _ = try? await client.send(.requestAdaptive(request))
        await rig.run(for: 3)
        return await outcome(of: request, client)
    }

    /// The app says yes, and the person says stop. Whichever reaches the service first, stop wins.
    @Test(arguments: [true, false])
    func aStopWinsAgainstAYes(stopArrivesFirst: Bool) async {
        let rig = Rig()
        await rig.start()
        rig.mac.setTemperatures(cpu: 97, gpu: 60)
        let stop: @MainActor (ServiceCommand) async -> Void = { command in
            guard case .answerRequest = command else { return }
            rig.wire.beforeHandling = nil
            rig.wire.beforeDelivery = nil
            await rig.model.returnToSystem()
        }
        if stopArrivesFirst { rig.wire.beforeHandling = stop } else { rig.wire.beforeDelivery = stop }
        let outcome = await request(rig, target: 66, timeLimit: nil)
        #expect(outcome == (stopArrivesFirst ? .cancelled : .accepted), "the yes was on its way")
        await rig.run(for: 60)
        #expect(rig.model.session == nil)
        #expect(await rig.service.session == nil)
        #expect(rig.mac.writes.isEmpty)
    }

    /// Someone types `windlet adaptive` while the app waits for the fans before it quits.
    @Test func nothingStartsWhileTheAppQuits() async throws {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        let client = commandLine(rig)
        var request: AdaptiveRequest?
        rig.wire.beforeHandling = { command in
            guard case .status = command else { return }
            rig.wire.beforeHandling = nil
            let typed = AdaptiveRequest(policy: .standard, madeAt: rig.mac.clock.now())
            #expect(try! await client.send(.requestAdaptive(typed)) == .requestQueued(id: typed.id))
            request = typed
        }
        #expect(await rig.model.prepareToQuit())
        #expect(await outcome(of: try #require(request), client) == .declined)
        #expect(await rig.service.session == nil)
    }

    @Test func commandLineSessionsBelongToTheAppAndSaySo() async {
        let rig = Rig()
        await rig.start()
        #expect(await request(rig, target: 66, timeLimit: 3600) == .accepted)
        #expect(rig.model.session?.origin == .commandLine)
        #expect(rig.model.presentation.text.contains("Started from the command line"))
        #expect(rig.model.policy.targetCelsius == 66)
        #expect(rig.model.settings.policy == .standard, "a request does not change the saved settings")
        #expect(rig.model.report.session?.secondsRemaining != nil)
        await rig.model.returnToSystem()
        await rig.run(for: 2)
        #expect(rig.model.presentation.title == "System")
    }

    @Test func aRequestDuringASessionChangesIt() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        let session = rig.model.session?.id
        #expect(await request(rig, target: 80, timeLimit: nil) == .accepted)
        #expect(rig.model.session?.id == session)
        #expect(rig.model.report.session?.configuredTarget == 80)
        #expect(rig.model.report.authority == .windlet, "without letting go of the fans in between")
    }

    @Test func validationBuildsStartOnlyInTheApp() async {
        let mac = SimulatedMac()
        let service = mac.makeService(supervisedLimit: .seconds(1800))
        await service.start()
        let app = Peer(role: .app, user: SimulatedMac.user)
        await service.peerConnected(app)
        let request = ServiceRequest(.requestAdaptive(AdaptiveRequest(policy: .standard, madeAt: mac.clock.now())))
        let reply = await service.handle(request, from: Peer(role: .commandLine, user: SimulatedMac.user))
        #expect(reply == .rejected(.supervisionRequired))
    }

    // MARK: - Settings during a session

    @Test func changesApplyWithoutInterruptingControl() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        for target in stride(from: 75.0, through: 82, by: 0.5) { rig.model.setTarget(target) }
        rig.model.setTimeLimit(3600)
        rig.model.setQuiet(true)
        await rig.run(for: 4)
        let session = rig.model.report.session
        #expect(session?.configuredTarget == 82)
        #expect(session?.style == .quiet)
        #expect(session?.secondsRemaining != nil, "the changes made at the same time are not lost")
        #expect(rig.model.report.authority == .windlet)
        #expect(!rig.mac.writes.contains { $0.kind == .returnToAutomatic })
    }

    // MARK: - Quitting

    @Test func quittingWaitsForTheFans() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        #expect(await rig.model.prepareToQuit())
        #expect(rig.macOSHasFans)
    }

    @Test func quittingReportsAnUnconfirmedReturn() async {
        let rig = Rig()
        await rig.start()
        await rig.takeOver()
        rig.mac.configure { $0.ignoresReturnOf = [0] }
        #expect(await !rig.model.prepareToQuit())
        #expect(rig.model.presentation.tone == .fault)
        #expect(rig.model.canReturn)
    }

    @Test func quittingWithoutASessionIsImmediate() async {
        let rig = Rig(.monitoringOnly)
        await rig.start()
        let before = rig.mac.elapsed
        #expect(await rig.model.prepareToQuit())
        #expect((rig.mac.elapsed - before).inSeconds < 0.1)
    }

    /// The service may be missing, not allowed yet or silent. Someone who only looked at the readings
    /// can quit at once.
    @Test(arguments: [ServiceSetupState.notRegistered, .awaitingApproval, .enabled])
    func onlyWatchingNeedsNoService(setup: ServiceSetupState) async {
        let rig = Rig(.signed)
        rig.setup.state = setup
        rig.wire.failure = .unreachable
        await rig.start()
        await rig.run(for: 5)
        #expect(rig.model.presentation.title.isEmpty == false)
        #expect(rig.model.report.hottest != nil)
        let before = rig.mac.elapsed
        #expect(await rig.model.prepareToQuit())
        #expect((rig.mac.elapsed - before).inSeconds < 0.1)
    }

    // MARK: - The fan service itself

    @Test func removingTheServiceReturnsTheFansFirst() async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        var hadFansBack: Bool?
        rig.setup.onUnregister = { hadFansBack = rig.macOSHasFans }
        await rig.model.removeService()
        #expect(hadFansBack == true)
        #expect(rig.model.setupState == .notRegistered)
        #expect(rig.model.presentation.action == .setUpService)
    }

    @Test func theServiceStaysWhileTheFansAreNotBack() async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        rig.mac.configure { $0.refusesReturnOf = [1] }
        await rig.model.removeService()
        #expect(rig.setup.calls.isEmpty)
        #expect(rig.model.notice?.contains("stays") == true)
    }

    /// The return does not work, but one look says that macOS has the fan. Whoever quits now has to hear
    /// that it is not confirmed, and the only program that can still help has to stay.
    @Test(arguments: [false, true])
    func oneWrongLookNeitherQuitsNorRemoves(isRefused: Bool) async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        rig.mac.configure {
            if isRefused { $0.refusesReturnOf = [1] } else { $0.ignoresReturnOf = [1] }
            $0.looksAtReturn[1] = SimulatedMac.Looks([.mode(.automatic)])
        }
        #expect(await !rig.model.prepareToQuit())
        #expect(rig.mac.falseLooks.count == 1)
        #expect(rig.mac.modes == [0, 1], "the second fan never went back")
        #expect(rig.model.presentation.title == "Return not confirmed")

        await rig.model.removeService()
        #expect(rig.setup.calls.isEmpty)
        #expect(rig.model.notice?.contains("stays") == true)
        #expect(rig.model.canReturn)

        // The hardware works again, and the button is still there.
        rig.mac.configure { $0 = SimulatedMac.Faults() }
        await rig.model.returnToSystem()
        await rig.run(for: 5)
        #expect(rig.macOSHasFans)
        #expect(rig.model.presentation.title == "System")
        #expect(await rig.model.prepareToQuit())
        await rig.model.removeService()
        #expect(rig.setup.calls == ["unregister"])
    }

    /// Another app takes the fans while they are on their way back. Windlet says what it knows, and does
    /// not stand in the way for longer than the other app does.
    @Test func fansThatMayBelongToAnotherAppAreNotForgotten() async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        await rig.model.returnToSystem()
        rig.mac.takeFansElsewhere(rpm: 3000)
        await rig.run(for: 10)
        #expect(rig.model.presentation.title == "Return not confirmed")
        #expect(rig.model.presentation.text.contains("Another app may have them"))
        #expect(await !rig.model.prepareToQuit())
        let writes = rig.mac.writes.count
        await rig.model.startAdaptive()
        #expect(rig.model.notice == Rejection.handoffPending.summary)
        await rig.run(for: 60)
        #expect(rig.mac.writes.count == writes)
        #expect(rig.mac.fansTakenElsewhere == [0, 1])

        rig.mac.fansTakenElsewhere.forEach(rig.mac.reclaimFan)
        await rig.run(for: 5)
        #expect(rig.model.presentation.title == "System")
        #expect(!rig.model.canReturn)
        #expect(await rig.model.prepareToQuit())
    }

    /// Fans that another app took after a confirmed return are none of Windlet's business.
    @Test func fansOfAnotherAppDoNotKeepTheService() async {
        let rig = Rig(.signed)
        await rig.start()
        await rig.takeOver()
        await rig.model.returnToSystem()
        await rig.run(for: 5)
        rig.mac.takeFansElsewhere(rpm: 3000)
        await rig.run(for: 5)
        #expect(rig.model.presentation.title == "Other controller")
        let writes = rig.mac.writes.count
        await rig.model.removeService()
        #expect(rig.setup.calls == ["unregister"])
        #expect(rig.mac.writes.count == writes)
        #expect(rig.mac.fansTakenElsewhere == [0, 1])
    }

    @Test func approvalIsNotTakenForGranted() async {
        let rig = Rig(.signed)
        rig.setup.state = .notRegistered
        rig.model.setVisible(true)
        await rig.start()
        #expect(rig.model.presentation.action == .setUpService)
        rig.model.registerService()
        await rig.run(for: 5)
        #expect(rig.model.presentation.title == "Waiting for approval")
        #expect(rig.model.presentation.action == .openSystemSettings)
        await rig.model.startAdaptive()
        #expect(rig.model.presentation.title == "Waiting for approval")
        rig.setup.state = .enabled
        await rig.run(for: 2)
        #expect(rig.model.presentation.action == .startAdaptive)
    }

    @Test func aFailedSetupIsExplained() async {
        let rig = Rig(.signed)
        rig.setup.state = .notRegistered
        rig.setup.error = CocoaError(.fileNoSuchFile)
        await rig.start()
        rig.model.registerService()
        #expect(rig.model.notice?.contains("could not be set up") == true)
        #expect(rig.model.setupState == .notRegistered)
    }

    // MARK: - The simulation

    @Test func theSimulationIsNotReachableWhileRealFansAreHeld() async {
        let rig = Rig(.signed)
        await rig.start()
        let shell = AppShell(loginItem: FakeLoginItem()) { rig.model }
        await rig.takeOver()
        await shell.enterSimulation()
        #expect(shell.simulation == nil)
        #expect(shell.model === rig.model)
    }

    @Test func theSimulationRunsByItselfAndEndsWithoutATrace() async throws {
        let rig = Rig(.monitoringOnly)
        await rig.start()
        let shell = AppShell(loginItem: FakeLoginItem()) { rig.model }
        await shell.enterSimulation()
        let simulation = try #require(shell.simulation)
        let start = simulation.mac.elapsed
        for _ in 0..<40 where shell.model.report.fans.isEmpty || simulation.mac.elapsed == start {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(simulation.mac.elapsed > start, "time passes on its own")
        #expect(shell.model.isSimulation)
        #expect(shell.model.presentation.action == .startAdaptive)
        shell.leaveSimulation()
        #expect(shell.simulation == nil)
        #expect(!shell.model.isSimulation || shell.model === rig.model)
    }
}
