import WindletCore

/// The same words in the app and on the command line.
extension StatusReport {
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
        case .protecting: "Maximum cooling"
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
        case .windlet: phase == .takingOver ? "Windlet is taking over the fans." : "Windlet controls the fans."
        case .returning: "The fans are on their way back to macOS."
        case .unconfirmed: "It is not confirmed that macOS has the fans back."
        case .otherController: "Another app controls the fans."
        case .unknown: "It is unknown who controls the fans."
        }
    }
}
