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
    /// The service was asked to stop and did not answer. Until it has, Adaptive may still be on,
    /// whatever the fans do at this moment.
    @Published private(set) var isStopUnanswered = false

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
    /// Quitting or removing the service. Nothing may start now.
    private var isLeaving = false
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
            isStopUnanswered: isStopUnanswered,
            isFromCommandLine: session?.origin == .commandLine,
            needsSupervision: needsSupervision
        )
    }
    /// The policy in force, or the one the next session will start with.
    var policy: AdaptivePolicy { session?.policy ?? settings.policy }

    /// Windlet has the fans, may have them, or is about to. Errs on the side of offering the way back.
    var canReturn: Bool {
        if session != nil || report.session != nil || isStopUnanswered { return true }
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

        if isVisible || setupState == .awaitingApproval || serviceFailure != nil { setupState = environment.setup.state }
        if let service {
            do {
                // A stop that got lost is repeated until the service has answered it.
                if isStopUnanswered { try await askToStop(service, quitting: false) }
                let question = nextQuestion()
                switch try await askForStatus(service) {
                case .status(let report, let request):
                    serviceFailure = nil
                    environment.monitor?.stop()
                    accept(report, question: question)
                    if let request { await answer(request, service: service) }
                    return
                case .rejected(let rejection): lostContact(.refused(rejection))
                default: lostContact(.invalidReply)
                }
            } catch {
                lostContact(error)
            }
        } else {
            // Nothing runs that could answer, or that could take over the fans.
            serviceFailure = nil
            isStopUnanswered = false
        }
        readDirectly()
    }

    /// The service, once an administrator has allowed it. The simulated one needs no approval.
    private var service: (any ServiceClient)? {
        setupState == .enabled || environment.monitor == nil ? environment.service : nil
    }

    private func askForStatus(_ service: any ServiceClient) async throws(ServiceConnectionFailure) -> ServiceReply {
        guard let current = session else { return try await service.send(.status) }
        var reply = try await renew(current, service)
        if reply == .rejected(.superseded) {
            // The Mac woke up since the last report. Having read the new one proves that this app works
            // now, and not only that it once did.
            let question = nextQuestion()
            let status = try await service.send(.status)
            guard case .status(let report, _) = status else { return status }
            accept(report, question: question)
            guard let current = session else { return status }
            reply = try await renew(current, service)
        }
        guard case .rejected(let rejection) = reply else { return reply }
        switch rejection {
        case .superseded, .staleSequence, .busy:
            break
        default:
            // The service ended the session. Its report says why.
            if session?.id == current.id { session = nil }
        }
        return try await service.send(.status)
    }

    private func renew(
        _ current: Session, _ service: any ServiceClient
    ) async throws(ServiceConnectionFailure) -> ServiceReply {
        session?.renewals += 1
        return try await service.send(.renew(session: current.id, sequence: current.renewals + 1, epoch: report.epoch))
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
        // A service that has fallen silent does not know, and that is no reason to forget.
        if report.source != .directReadOnly, report.authority != .unknown {
            mayStillHoldFans = [.windlet, .returning, .unconfirmed].contains(report.authority)
        }
        if report.session == nil { session = nil }
        history.add(report, at: environment.now())
    }

    // MARK: - Starting

    func startAdaptive(isSupervised: Bool = false) async {
        guard !isStarting, !isLeaving, !isStopUnanswered, let service else { return }
        notice = nil
        isStarting = true
        defer { isStarting = false }
        let returnsBefore = returns
        let question = nextQuestion()
        let policy = settings.policy
        // The report on screen is what the person decided on.
        let request = BeginSession(
            policy: policy, timeLimit: settings.timeLimit, isSupervised: isSupervised, epoch: report.epoch
        )
        do {
            switch try await service.send(.begin(request)) {
            case .began(let grant, let report):
                // If someone chose System while this was on its way, the session is already over.
                guard returns == returnsBefore else { return }
                session = Session(id: grant.id, origin: .app, policy: policy)
                accept(report, question: question)
            case .rejected(let rejection):
                notice = rejection.summary
            default:
                notice = ServiceConnectionFailure.invalidReply.summary
            }
        } catch {
            lostContact(error)
            notice = error.summary
        }
    }

    /// The service passes on requests only from the command line of the same signed-in user. That
    /// person already said what they want, so the app does not ask again. It shows where the
    /// session came from.
    ///
    /// The app only says yes or no. Whether the request still counts, and what comes of it, is up to
    /// the service, which knows of every stop in between.
    private func answer(_ request: AdaptiveRequest, service: any ServiceClient) async {
        guard request.id != lastAnsweredRequest else { return }
        lastAnsweredRequest = request.id
        let isAccepted = !isLeaving && !isStopUnanswered
        let returnsBefore = returns
        let question = nextQuestion()
        do {
            let reply = try await service.send(.answerRequest(id: request.id, isAccepted: isAccepted))
            guard isAccepted, returns == returnsBefore else { return }
            switch reply {
            case .began(let grant, let report):
                session = Session(id: grant.id, origin: .commandLine, policy: request.policy)
                accept(report, question: question)
            case .status(let report, _):
                // It changed the session that was already there.
                session?.policy = request.policy
                accept(report, question: question)
            default:
                // The command line hears from the service why nothing came of it.
                break
            }
        } catch {
            lostContact(error)
        }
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
        do {
            try await askToStop(service, quitting: quitting)
        } catch {
            serviceFailure = error
        }
    }

    /// Only the answer of the service makes a stop final. Anything else leaves it open.
    private func askToStop(_ service: any ServiceClient, quitting: Bool) async throws(ServiceConnectionFailure) {
        let question = nextQuestion()
        do throws(ServiceConnectionFailure) {
            switch try await service.send(.release(quitting: quitting)) {
            case .status(let report, _):
                serviceFailure = nil
                accept(report, question: question)
            case .rejected(.notActiveUser):
                // An answer, too: the session belongs to someone else, and so does the end of it.
                notice = Rejection.notActiveUser.summary
            case .rejected(let rejection):
                throw .refused(rejection)
            default:
                throw .invalidReply
            }
            isStopUnanswered = false
        } catch {
            isStopUnanswered = true
            throw error
        }
    }

    /// Ends any session and waits until the service says that this is done and the fans are back. If
    /// no service can be running, the fans have the last word.
    private func releaseAndConfirm(quitting: Bool) async -> Bool {
        await release(quitting: quitting)
        let deadline = environment.now() + 20
        /// When the first of an unbroken row of readings found both fans in automatic mode.
        var automaticSince: Double?
        while true {
            if service == nil {
                if report.source == .directReadOnly, report.authority == .macOS, let age = report.ageInSeconds {
                    let takenAt = environment.now() - age
                    if let automaticSince, takenAt - automaticSince >= 0.5 { return true }
                    automaticSince = automaticSince ?? takenAt
                } else {
                    automaticSince = nil
                }
            } else if !isStopUnanswered, serviceFailure == nil {
                switch report.authority {
                // The service blames another app only if it has nothing left to return itself.
                case .macOS, .otherController: if report.session == nil { return true }
                case .unconfirmed: return false
                case .windlet, .returning, .unknown: break
                }
            }
            guard environment.now() < deadline else { return false }
            await environment.pause(.milliseconds(500))
            await refresh()
        }
    }

    /// False if it is not confirmed that macOS has the fans and keeps them.
    func prepareToQuit() async -> Bool {
        savePendingSettings()
        guard canReturn else { return true }
        isLeaving = true
        defer { isLeaving = false }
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

    /// Does not wait for the pause any longer.
    func savePendingSettings() {
        guard let pendingCommit else { return }
        pendingCommit.cancel()
        self.pendingCommit = nil
        saveSettings()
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
        isLeaving = true
        defer { isLeaving = false }
        guard await releaseAndConfirm(quitting: false) else {
            if service != nil, let serviceFailure {
                notice = "The fan service stays, because it did not say that it is done. \(serviceFailure.summary) "
                    + "Turn it off under Login Items in System Settings, restart the Mac and remove it then."
            } else {
                notice = "The fan service stays until macOS has the fans back. \(report.returnAdvice)"
            }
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
