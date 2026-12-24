/// The complete state shown by the app and printed by `windlet status --json`.
///
/// One type for every client, so the app and the CLI cannot disagree about what is going on.
public struct StatusReport: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public enum Source: String, Codable, Sendable {
        case simulation
        /// Read directly from the hardware by this process, without any ability to change it.
        case directReadOnly
        case service
    }

    public enum Phase: String, Codable, Sendable {
        /// Nothing could be read, so nothing is claimed.
        case unavailable
        /// No session. See `authority` for who has the fans.
        case system
        /// A session is armed; macOS still has the fans.
        case waiting
        case takingOver
        case active
        case protecting
        case returning
        /// The return to macOS could not be confirmed.
        case unconfirmed
    }

    /// Who has the fans, judged from what the fans themselves report. Never from intent.
    public enum Authority: String, Codable, Sendable {
        case unknown
        case macOS
        case windlet
        case returning
        case unconfirmed
        case otherController
    }

    /// A stable code for scripts and a sentence for people.
    public struct Message: Codable, Hashable, Sendable {
        public var code: String
        public var text: String

        public init(code: String, text: String) {
            self.code = code
            self.text = text
        }
    }

    public struct Fan: Codable, Hashable, Sendable {
        public var index: Int
        public var name: String
        public var actualRPM: Double
        /// The target the fan reports.
        public var targetRPM: Double
        /// The target Windlet last asked for, if it has the fan.
        public var commandedRPM: Double?
        public var minimumRPM: Double
        public var maximumRPM: Double
        /// `automatic`, `forced` or `unrecognized`.
        public var mode: String
        /// `settling`, `verified`, `suspect` or `failed` while Windlet has the fan.
        public var check: String?

        public init(state: FanState, commandedRPM: Double?, verdict: FanVerdict?) {
            index = state.id.index
            name = state.id.description
            actualRPM = state.actualRPM.rounded()
            targetRPM = state.targetRPM.rounded()
            self.commandedRPM = commandedRPM?.rounded()
            minimumRPM = state.limits.minimum.rounded()
            maximumRPM = state.limits.maximum.rounded()
            mode = switch state.mode {
            case .automatic: "automatic"
            case .forced: "forced"
            case .unrecognized: "unrecognized"
            }
            check = switch verdict {
            case nil: nil
            case .settling: "settling"
            case .verified: "verified"
            case .suspect: "suspect"
            case .failed: "failed"
            }
        }
    }

    public struct Session: Codable, Hashable, Sendable {
        public var configuredTarget: Double
        /// The target steering the fans right now. Absent while macOS has the fans and during
        /// maximum cooling, because no target applies then.
        public var effectiveTarget: Double?
        public var style: ResponseStyle
        public var runsOnBattery: Bool
        /// Time until the session ends by itself, if it has a limit.
        public var secondsRemaining: Double?

        public init(
            configuredTarget: Double,
            effectiveTarget: Double?,
            style: ResponseStyle,
            runsOnBattery: Bool,
            secondsRemaining: Double?
        ) {
            self.configuredTarget = configuredTarget
            self.effectiveTarget = effectiveTarget
            self.style = style
            self.runsOnBattery = runsOnBattery
            self.secondsRemaining = secondsRemaining
        }
    }

    public struct Release: Codable, Hashable, Sendable {
        public var reason: Message
        public var isFault: Bool
        /// True once both fans have reported automatic mode twice in a row.
        public var isConfirmed: Bool

        public init(reason: Message, isFault: Bool, isConfirmed: Bool) {
            self.reason = reason
            self.isFault = isFault
            self.isConfirmed = isConfirmed
        }
    }

    public var schemaVersion = StatusReport.currentSchemaVersion
    public var source: Source
    public var phase: Phase
    public var authority: Authority
    public var message: Message
    public var host: HostIdentity
    public var hottest: GroupReading?
    public var groups: [GroupReading]
    public var fans: [Fan]
    public var thermalPressure: ThermalPressure
    public var powerSource: PowerSource
    public var session: Session?
    /// Empty when fan control is available.
    public var controlBlockers: [Message]
    public var lastRelease: Release?
    /// Age of the readings in seconds when this report was handed out. Absent without readings.
    public var ageInSeconds: Double?

    public init(
        source: Source,
        phase: Phase,
        authority: Authority,
        message: Message,
        host: HostIdentity,
        hottest: GroupReading? = nil,
        groups: [GroupReading] = [],
        fans: [Fan] = [],
        thermalPressure: ThermalPressure = .nominal,
        powerSource: PowerSource = .unknown,
        session: Session? = nil,
        controlBlockers: [Message] = [],
        lastRelease: Release? = nil,
        ageInSeconds: Double? = nil
    ) {
        self.source = source
        self.phase = phase
        self.authority = authority
        self.message = message
        self.host = host
        self.hottest = hottest
        self.groups = groups
        self.fans = fans
        self.thermalPressure = thermalPressure
        self.powerSource = powerSource
        self.session = session
        self.controlBlockers = controlBlockers
        self.lastRelease = lastRelease
        self.ageInSeconds = ageInSeconds
    }

    public var isControlAvailable: Bool { controlBlockers.isEmpty }

    /// True only when the fans themselves say macOS has them.
    public var isSystemConfirmed: Bool { authority == .macOS }

    /// What a person can still do when the fans do not go back.
    public static let unconfirmedAdvice =
        "Try again. If that does not help, save your work and shut the Mac down."
}

extension StatusReport.Message {
    public init(_ reason: DecisionReason) {
        self.init(code: reason.code, text: reason.summary)
    }

    public init(_ reason: ReleaseReason) {
        self.init(code: reason.code, text: reason.summary)
    }

    public init(_ blocker: ControlBlocker) {
        self.init(code: blocker.code, text: blocker.summary)
    }
}
