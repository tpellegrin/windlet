import Combine
import Foundation
import WindletClient
import WindletCore
import WindletService

/// The app's side of a session: what is known, what the person wants, and the regular sign of life
/// the fan service insists on.
///
/// All of it runs on the main actor on purpose. If the app hangs, renewals stop with it, and the
/// service returns the fans.
@MainActor
final class AppModel: ObservableObject {
    struct Environment {
        /// The fan service, or the one on the simulated Mac. Nil in builds that only monitor.
        var service: (any ServiceClient)?
        /// Reads the fans directly while there is no service to ask. Nil in the simulation.
        var monitor: (any Monitoring)?
        var setup: any ServiceSetup
        var settings: SettingsStore
        /// Set in validation builds: a session starts only after someone confirmed being present.
        var needsSupervision = false
        /// Seconds on a clock that keeps running during sleep.
        var now: @MainActor () -> Double
        var pause: @MainActor (Duration) async -> Void
    }

    struct Session: Hashable {
        enum Origin { case app, commandLine }

        let id: UUID
        let origin: Origin
        var policy: AdaptivePolicy
        fileprivate(set) var renewals: UInt64 = 0
    }

    @Published private(set) var report: StatusReport
    @Published private(set) var history = History()
    /// The session this app keeps alive. The report says whether the service still knows it.
    @Published private(set) var session: Session? {
        didSet { if (session == nil) != (oldValue == nil) { updateActivity() } }
    }
    @Published private(set) var setupState: ServiceSetupState
    @Published private(set) var settings: Settings
    /// Why something the person asked for did not happen, or what they should know.
    @Published private(set) var notice: String?
    @Published private(set) var isStarting = false

    let needsSupervision: Bool
    private let environment: Environment
    private var loop: Task<Void, Never>?
    private var pendingCommit: Task<Void, Never>?
    private var pendingTimeLimit = TimeLimitChange.keep
    private var isRefreshing = false
    private var isVisible = false
    private var serviceFailure: ServiceConnectionFailure?
    /// The service had the fans when it was last heard from.
    private var mayStillHoldFans = false
    private var lastAnsweredRequest: UUID?
    /// Counts returns to System, so that a session granted just before one is not kept.
    private var returns = 0
    /// Answers can overtake each other. Only the one to the latest question counts.
    private var lastQuestion = 0
    private var lastAnswer = 0
    private var activity: (any NSObjectProtocol)?

    init(environment: Environment) {
        self.environment = environment
        needsSupervision = environment.needsSupervision
        setupState = environment.setup.state
        let (settings, problem) = environment.settings.load()
        self.settings = settings
        notice = problem?.summary
        report = StatusReport(
            source: environment.monitor == nil ? .simulation : .directReadOnly,
            phase: .unavailable,
            authority: .unknown,
            message: StatusReport.Message(code: "starting", text: "Reading the fans and sensors."),
            host: HostIdentity(model: "", systemVersion: "", systemBuild: "")
        )
    }

    // MARK: - What the views need to know

    var isSimulation: Bool { report.source == .simulation }
    var presentation: Presentation {
        Presentation(
            report: report,
            setup: setupState,
            serviceFailure: serviceFailure,
            isFromCommandLine: session?.origin == .commandLine,
            needsSupervision: needsSupervision
        )
    }
    /// The policy in force, or the one the next session will start with.
    var policy: AdaptivePolicy { session?.policy ?? settings.policy }

    /// Windlet has the fans, may have them, or is about to. Errs on the side of offering the way back.
    var canReturn: Bool {
        if session != nil || report.session != nil { return true }
        switch report.authority {
        case .windlet, .returning, .unconfirmed: return true
        case .macOS: return false
        case .unknown, .otherController: return serviceFailure != nil
        }
    }

    var now: Double { environment.now() }

    // MARK: - Keeping in touch

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard let pause = self?.interval else { return }
                try? await Task.sleep(for: pause)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        environment.monitor?.stop()
    }

    func setVisible(_ isVisible: Bool) {
        self.isVisible = isVisible
        if isVisible { Task { await refresh() } }
    }

    /// Well below the service's ten seconds, even if a renewal or two get lost.
    private var interval: Duration {
        switch report.phase {
        case .returning, .takingOver: .milliseconds(500)
        default: isVisible ? .seconds(1) : .seconds(2)
        }
    }

    /// One round: prove that the app is alive, learn the current state, act on requests.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        if isVisible || setupState == .awaitingApproval { setupState = environment.setup.state }
        if let service {
            let question = nextQuestion()
            do {
                let reply = try await askForStatus(service)
                serviceFailure = nil
                environment.monitor?.stop()
                if case .status(let report, let request) = reply {
                    accept(report, question: question)
                    if let request { await answer(request, service: service) }
                }
                return
            } catch {
                lostContact(error)
            }
        }
        readDirectly()
    }

    /// The service, once an administrator has allowed it. The simulated one needs no approval.
    private var service: (any ServiceClient)? {
        setupState == .enabled || environment.monitor == nil ? environment.service : nil
    }

    private func askForStatus(_ service: any ServiceClient) async throws(ServiceConnectionFailure) -> ServiceReply {
        guard let current = session else { return try await service.send(.status) }
        session?.renewals += 1
        let reply = try await service.send(.renew(session: current.id, sequence: current.renewals + 1))
        guard case .rejected(let rejection) = reply else { return reply }
        switch rejection {
        case .staleSequence, .busy:
            break
        default:
            // The service ended the session. Its report says why.
            if session?.id == current.id { session = nil }
        }
        return try await service.send(.status)
    }

    /// A failed request also ends the connection, and with it the session on the other side.
    private func lostContact(_ failure: ServiceConnectionFailure) {
        serviceFailure = failure
        if session != nil {
            session = nil
            notice = "\(failure.summary) It returns the fans to macOS on its own once it loses contact with this app."
        }
    }

    private func readDirectly() {
        guard let monitor = environment.monitor else {
            let failure = serviceFailure ?? .unreachable
            report.phase = .unavailable
            report.authority = .unknown
            report.message = StatusReport.Message(code: "service-unreachable", text: failure.summary)
            return
        }
        monitor.start()
        var report = monitor.report()
        if report.authority == .macOS { mayStillHoldFans = false }
        if report.authority == .otherController, mayStillHoldFans {
            // Not another app: the service took these fans and has not been heard from since.
            report.phase = .unconfirmed
            report.authority = .unconfirmed
            report.message = StatusReport.Message(code: "service-lost", text: StatusReport.unconfirmedAdvice)
        }
        accept(report, question: nextQuestion())
    }

    private func nextQuestion() -> Int {
        lastQuestion += 1
        return lastQuestion
    }

    private func accept(_ report: StatusReport, question: Int) {
        guard question > lastAnswer else { return }
        lastAnswer = question
        self.report = report
        if report.source != .directReadOnly {
            mayStillHoldFans = [.windlet, .returning, .unconfirmed].contains(report.authority)
        }
        if report.session == nil { session = nil }
        history.add(report, at: environment.now())
    }

    // MARK: - Starting

    func startAdaptive(isSupervised: Bool = false) async {
        guard !isStarting, let service else { return }
        notice = nil
        await begin(settings.policy, timeLimit: settings.timeLimit, origin: .app, isSupervised: isSupervised, service)
    }

    @discardableResult
    private func begin(
        _ policy: AdaptivePolicy,
        timeLimit: Double?,
        origin: Session.Origin,
        isSupervised: Bool,
        _ service: any ServiceClient
    ) async -> Bool {
        isStarting = true
        defer { isStarting = false }
        let returnsBefore = returns
        let question = nextQuestion()
        do {
            let request = BeginSession(policy: policy, timeLimit: timeLimit, isSupervised: isSupervised)
            switch try await service.send(.begin(request)) {
            case .began(let grant, let report):
                guard returns == returnsBefore else {
                    // Someone chose System while this was on its way.
                    _ = try await service.send(.release(quitting: false))
                    return false
                }
                session = Session(id: grant.id, origin: origin, policy: policy)
                accept(report, question: question)
                return true
            case .rejected(let rejection):
                notice = rejection.summary
            default:
                notice = ServiceConnectionFailure.invalidReply.summary
            }
        } catch {
            lostContact(error)
            notice = error.summary
        }
        return false
    }

    /// The service passes on requests only from the command line of the same signed-in user. That
    /// person already said what they want, so the app does not ask again. It shows where the
    /// session came from.
    private func answer(_ request: AdaptiveRequest, service: any ServiceClient) async {
        guard request.id != lastAnsweredRequest else { return }
        lastAnsweredRequest = request.id
        var isAccepted = false
        if let current = session {
            let limit = request.timeLimit.map(TimeLimitChange.set) ?? .remove
            let command = ServiceCommand.update(session: current.id, policy: request.policy, timeLimit: limit)
            if case .status(let report, _)? = try? await service.send(command) {
                session?.policy = request.policy
                accept(report, question: nextQuestion())
                isAccepted = true
            }
        } else {
            isAccepted = await begin(
                request.policy, timeLimit: request.timeLimit, origin: .commandLine, isSupervised: false, service
            )
        }
        _ = try? await service.send(.answerRequest(id: request.id, isAccepted: isAccepted))
    }

    // MARK: - Returning to System

    /// Works whatever the settings, the sensors or this app's idea of the state are.
    func returnToSystem() async {
        notice = nil
        await release(quitting: false)
    }

    private func release(quitting: Bool) async {
        returns += 1
        // Renewals stop here. Should the request get lost, the service still lets go when the
        // lease runs out.
        session = nil
        // Whatever the setup looks like: if there is a service, it gets the request.
        guard let service = environment.service else { return }
        let question = nextQuestion()
        do {
            switch try await service.send(.release(quitting: quitting)) {
            case .status(let report, _): accept(report, question: question)
            case .rejected(let rejection): notice = rejection.summary
            default: notice = ServiceConnectionFailure.invalidReply.summary
            }
        } catch {
            serviceFailure = error
            notice = "\(error.summary) Without contact to this app it returns the fans within ten seconds."
        }
    }

    /// Ends any session and waits until the fans themselves say that macOS has them.
    private func releaseAndConfirm(quitting: Bool) async -> Bool {
        guard canReturn else { return true }
        await release(quitting: quitting)
        for _ in 0..<80 {
            switch report.authority {
            case .macOS: return true
            case .otherController: return serviceFailure == nil
            case .unconfirmed: return false
            case .windlet, .returning, .unknown: break
            }
            await environment.pause(.milliseconds(250))
            await refresh()
        }
        return false
    }

    /// False if it is not confirmed that macOS has the fans.
    func prepareToQuit() async -> Bool {
        if let pendingCommit {
            pendingCommit.cancel()
            saveSettings()
        }
        return await releaseAndConfirm(quitting: true)
    }

    // MARK: - Settings

    func setTarget(_ celsius: Double) {
        change { try? AdaptivePolicy(targetCelsius: celsius.rounded(), style: $0.style, runsOnBattery: $0.runsOnBattery) }
    }

    func setQuiet(_ isQuiet: Bool) {
        change {
            try? AdaptivePolicy(
                targetCelsius: $0.targetCelsius, style: isQuiet ? .quiet : .balanced, runsOnBattery: $0.runsOnBattery
            )
        }
    }

    func setRunsOnBattery(_ runsOnBattery: Bool) {
        change { try? AdaptivePolicy(targetCelsius: $0.targetCelsius, style: $0.style, runsOnBattery: runsOnBattery) }
    }

    func setTimeLimit(_ seconds: Double?) {
        settings.timeLimit = seconds
        pendingTimeLimit = seconds.map(TimeLimitChange.set) ?? .remove
        commit()
    }

    func setShowsTemperatureInMenuBar(_ isShown: Bool) {
        settings.showsTemperatureInMenuBar = isShown
        commit()
    }

    func dismissNotice() { notice = nil }

    /// Applies one change to the saved policy and, separately, to a running session, which may have
    /// been started with a different one.
    private func change(_ edit: (AdaptivePolicy) -> AdaptivePolicy?) {
        if let changed = edit(settings.policy) { settings.policy = changed }
        if let current = session?.policy, let changed = edit(current) { session?.policy = changed }
        commit()
    }

    /// Waits for a pause, so that dragging the slider is one change and not fifty.
    private func commit() {
        pendingCommit?.cancel()
        pendingCommit = Task {
            await environment.pause(.milliseconds(300))
            guard !Task.isCancelled else { return }
            pendingCommit = nil
            saveSettings()
            let timeLimit = pendingTimeLimit
            pendingTimeLimit = .keep
            guard let session, let service else { return }
            let question = nextQuestion()
            let command = ServiceCommand.update(session: session.id, policy: session.policy, timeLimit: timeLimit)
            if case .status(let report, _)? = try? await service.send(command) { accept(report, question: question) }
        }
    }

    private func saveSettings() {
        do { try environment.settings.save(settings) } catch { notice = error.summary }
    }

    // MARK: - Setting up the fan service

    func registerService() {
        notice = nil
        do {
            try environment.setup.register()
        } catch {
            notice = "The fan service could not be set up: \(error.localizedDescription)"
        }
        setupState = environment.setup.state
    }

    func openSystemSettings() { environment.setup.openSystemSettings() }

    /// Gives the fans back first. The service is the only program that could still do that.
    func removeService() async {
        notice = nil
        guard await releaseAndConfirm(quitting: false) else {
            notice = "The fan service stays until macOS has the fans back. \(StatusReport.unconfirmedAdvice)"
            return
        }
        do {
            try await environment.setup.unregister()
        } catch {
            notice = "The fan service could not be removed: \(error.localizedDescription)"
        }
        setupState = environment.setup.state
        await refresh()
    }

    // MARK: -

    /// Asks macOS not to slow this app down in the background while the service counts on it. The
    /// Mac may still go to sleep.
    private func updateActivity() {
        if session != nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "An Adaptive session needs regular renewal"
            )
        } else if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}
