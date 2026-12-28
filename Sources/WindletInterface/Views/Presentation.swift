import WindletClient
import WindletCore
import WindletService

/// What the app says in a given situation, decided in one place so that the menu bar, the popover
/// and VoiceOver agree.
struct Presentation: Hashable {
    enum Tone { case calm, active, attention, fault }

    /// What to offer when there is nothing to return.
    enum Action { case startAdaptive, confirmPresence, setUpService, openSystemSettings, trySimulation }

    let title: String
    /// Set when this app can only watch.
    let tag: String?
    let text: String
    /// When a session ends by itself.
    let timeLimit: String?
    /// The last time the fans or the session changed hands, and why.
    let lastChange: String?
    let symbol: String
    let tone: Tone
    /// What the button is called that ends everything.
    let returnTitle: String
    let action: Action?

    init(
        report: StatusReport,
        setup: ServiceSetupState,
        serviceFailure: ServiceConnectionFailure? = nil,
        isStopUnanswered: Bool = false,
        isFromCommandLine: Bool = false,
        needsSupervision: Bool = false
    ) {
        timeLimit = report.session?.secondsRemaining.map { "Adaptive ends in \(Duration.seconds($0).shortText)." }
        guard !isStopUnanswered else {
            title = "Stop not confirmed"
            tag = nil
            text = Self.explainUnansweredStop(serviceFailure ?? .unreachable, report)
            lastChange = nil
            (symbol, tone) = ("exclamationmark.triangle.fill", .fault)
            returnTitle = "Try Again"
            action = nil
            return
        }

        let isAwaitingApproval = setup == .awaitingApproval && report.phase == .system && report.authority == .macOS
        title = isAwaitingApproval ? "Waiting for approval" : report.stateTitle
        tag = report.source == .directReadOnly && report.phase == .system ? report.sourceTitle : nil
        (symbol, tone) = isAwaitingApproval ? ("lock.shield", .attention) : Self.appearance(of: report)

        // Who has the fans comes first, then why.
        var sentences: [String] = []
        if report.phase != .unavailable { sentences.append(report.authorityText) }
        if report.message.text != report.authorityText { sentences.append(report.message.text) }
        if isFromCommandLine { sentences.append("Started from the command line.") }
        if report.phase == .system, let release = report.lastRelease,
           !Self.expectedReleases.contains(release.reason.code) {
            sentences.append("Adaptive ended: \(release.reason.text)")
        }
        let blocker = report.controlBlockers.first
        let isOnlyServiceMissing = blocker?.code == ControlBlocker.serviceNotEnabled.code
        if report.phase == .system || report.phase == .unavailable, let blocker {
            sentences.append(isOnlyServiceMissing ? Self.advice(setup, serviceFailure) : blocker.text)
        }
        let text = sentences.joined(separator: " ")
        self.text = text
        lastChange = report.transitions.last.map { change in
            text.contains(change.reason.text) ? change.text : "\(change.text) \(change.reason.text)"
        }

        returnTitle = switch report.phase {
        case .waiting: "End Adaptive"
        case .unconfirmed: "Try Again"
        default: "Return to System"
        }
        action = switch report.phase {
        case .system where report.authority == .macOS && blocker == nil:
            needsSupervision ? .confirmPresence : .startAdaptive
        case .system where isOnlyServiceMissing:
            switch setup {
            case .notRegistered: .setUpService
            case .awaitingApproval: .openSystemSettings
            case .notOffered, .enabled: nil
            }
        case .system, .unavailable:
            blocker == nil || isOnlyServiceMissing ? nil : .trySimulation
        default:
            nil
        }
    }

    /// Says what is known and what is not. That the fans are with macOS right now does not mean that
    /// Adaptive is over.
    private static func explainUnansweredStop(_ failure: ServiceConnectionFailure, _ report: StatusReport) -> String {
        var sentences = [
            failure.summary, "Adaptive may still be on. Windlet keeps asking.",
            "A working service also ends it by itself within ten seconds without this app.",
        ]
        if report.phase != .unavailable { sentences.append("Right now: \(report.authorityText)") }
        sentences.append(StatusReport.unconfirmedAdvice)
        return sentences.joined(separator: " ")
    }

    /// Endings the person asked for need no explanation.
    private static let expectedReleases = [ReleaseReason.requested.code, ReleaseReason.ownerQuit.code]

    private static func advice(_ setup: ServiceSetupState, _ failure: ServiceConnectionFailure?) -> String {
        switch setup {
        case .notOffered, .notRegistered: "Adaptive needs the fan service, which is not set up yet."
        case .awaitingApproval: "To finish the setup, allow Windlet under Login Items in System Settings."
        case .enabled: (failure ?? .unreachable).summary
        }
    }

    /// A filled fan means that Windlet has the fans. An outlined one means that macOS has them.
    private static func appearance(of report: StatusReport) -> (symbol: String, tone: Tone) {
        switch report.phase {
        case .unavailable: ("questionmark.circle", .attention)
        case .system:
            switch report.authority {
            case .macOS: ("fanblades", .calm)
            case .otherController: ("hand.raised", .attention)
            default: ("questionmark.circle", .attention)
            }
        case .waiting: ("fanblades", .active)
        case .takingOver, .active: ("fanblades.fill", .active)
        case .protecting: ("thermometer.high", .attention)
        case .returning: ("arrow.uturn.backward", .active)
        case .unconfirmed: ("exclamationmark.triangle.fill", .fault)
        }
    }
}

/// The menu bar item in words and in brief.
struct MenuBarLabel: Hashable {
    let symbol: String
    /// Next to the symbol. Empty if there is nothing worth the space.
    let text: String
    let spokenText: String

    init(report: StatusReport, presentation: Presentation, showsTemperature: Bool) {
        symbol = presentation.symbol
        let hottest = report.phase == .unavailable ? nil : report.hottest
        var parts: [String] = []
        // Nobody should take a simulated temperature for a real one.
        if report.source == .simulation { parts.append("SIM") }
        if showsTemperature, let degrees = hottest?.celsius.wholeNumber { parts.append("\(degrees)°") }
        text = parts.joined(separator: " ")

        var spoken = "Windlet"
        if report.source == .simulation { spoken += " simulation" }
        spoken += ", \(presentation.title)"
        if let tag = presentation.tag { spoken += ", \(tag.lowercased())" }
        if let hottest {
            spoken += ", \(hottest.group.title) \(hottest.celsius.degreesText)"
        } else if report.phase != .unavailable, let coverage = report.coverage, !coverage.isComplete {
            spoken += ", only \(coverage.summary) readable"
        }
        spokenText = spoken
    }
}
