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
        #expect(rig.model.notice?.contains("within ten seconds") == true)
        #expect(rig.model.canReturn, "the button stays while nobody knows")
        await rig.run(for: 12)
        #expect(rig.macOSHasFans)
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

    // MARK: - Losing the service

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

    private func request(_ rig: Rig, target: Double, timeLimit: Double?) async -> AdaptiveRequest.Outcome? {
        let commandLine = LocalServiceClient(
            service: rig.service, peer: Peer(role: .commandLine, user: SimulatedMac.user)
        )
        let request = AdaptiveRequest(policy: try! AdaptivePolicy(targetCelsius: target), timeLimit: timeLimit)
        _ = try? await commandLine.send(.requestAdaptive(request))
        await rig.run(for: 3)
        guard case .requestOutcome(let outcome)? = try? await commandLine.send(.requestOutcome(id: request.id)) else {
            return nil
        }
        return outcome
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
        let service = SimulatedMac().makeService(supervisedLimit: .seconds(1800))
        await service.start()
        let app = Peer(role: .app, user: SimulatedMac.user)
        await service.peerConnected(app)
        let request = ServiceRequest(.requestAdaptive(AdaptiveRequest(policy: .standard)))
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
