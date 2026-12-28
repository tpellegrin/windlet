import WindletCore

/// The same words in the app and on the command line.
extension StatusReport {
    /// Maximum cooling can begin with the takeover. It is one all the same until every fan has a target.
    private var isTakingOver: Bool {
        phase == .takingOver || fans.contains { $0.check == "pending" && $0.commandedRPM == nil }
    }

    /// One or two words for the current state.
    public var stateTitle: String {
        switch phase {
        case .unavailable: "Unavailable"
        case .system:
            switch authority {
            case .macOS: "System"
            case .otherController: "Other controller"
            default: "Unknown"
            }
        case .waiting: "Adaptive, waiting"
        case .takingOver: "Adaptive, taking over"
        case .active: "Adaptive"
        // The phase is what Windlet asked for. Only the fans can say that it is so.
        case .protecting: areSpeedsReached == true ? "Maximum cooling" : "Maximum cooling requested"
        case .returning: "Returning to System"
        case .unconfirmed: "Return not confirmed"
        }
    }

    public var sourceTitle: String {
        switch source {
        case .simulation: "Simulation"
        case .directReadOnly: "Monitoring only"
        case .service: "Fan service"
        }
    }

    /// Who has the fans, as a sentence. Never says macOS unless the fans say so.
    public var authorityText: String {
        switch authority {
        case .macOS: "macOS controls the fans."
        case .windlet: isTakingOver ? "Windlet is taking over the fans." : "Windlet controls the fans."
        case .returning: "The fans are on their way back to macOS."
        case .unconfirmed: "It is not confirmed that macOS has the fans back."
        case .otherController: "Another app controls the fans."
        case .unknown: "It is unknown who controls the fans."
        }
    }
}

extension StatusReport.Transition {
    /// What happened, as a short sentence without its period.
    public var title: String {
        switch kind {
        case .armed: "Adaptive started"
        case .tookOver: "Windlet took over the fans"
        case .returned: "macOS got the fans back"
        case .takenByOthers: "A fan was out again right after Windlet let go"
        case .returnFailed: "The return to macOS was not confirmed"
        case .ended: "Adaptive ended"
        }
    }

    /// "Windlet took over the fans 3 min ago."
    public var text: String { "\(title) \(Duration.seconds(secondsAgo).shortText) ago." }
}

extension StatusReport.Fan {
    /// The most Quiet asks of this fan: the limit in force, or else the usual one.
    public var usualQuietLimitRPM: Double? {
        quietLimitRPM ?? FanLimits(minimum: minimumRPM, maximum: maximumRPM)?
            .rpm(forDemand: AdaptiveTuning().quietCeiling)
    }
}
