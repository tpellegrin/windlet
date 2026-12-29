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
        /// The return to macOS could not be confirmed. A fan may still be out, or be with another app by
        /// now. Nothing starts until every fan is seen with macOS.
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
        /// The target Windlet decided on last, if it has the fan. An intention: it differs from
        /// `commandedRPM` as long as it has not reached the fan.
        public var requestedRPM: Double?
        /// The last target the fan has accepted from Windlet, if Windlet has it. Whether the fan keeps
        /// it shows in `targetRPM`, and whether it turns accordingly in `actualRPM`.
        public var commandedRPM: Double?
        public var minimumRPM: Double
        public var maximumRPM: Double
        /// The most Quiet asks of this fan in ordinary operation. Absent without a quiet session and
        /// during maximum cooling, which ignores it.
        public var quietLimitRPM: Double?
        /// `automatic` or `system` while macOS has the fan, otherwise `forced` or `unrecognized`.
        public var mode: String
        /// While Windlet has the fan: `pending` until it has accepted the target, `settling` until it
        /// has been seen there, then `verified`. `suspect` or `failed` if something disagrees.
        public var check: String?

        /// - Parameter quietCeiling: the share of the fan's range that Quiet may use right now.
        public init(
            state: FanState, requestedRPM: Double? = nil, commandedRPM: Double?, verdict: FanVerdict?,
            quietCeiling: Double? = nil
        ) {
            index = state.id.index
            name = state.id.description
            actualRPM = state.actualRPM.rounded()
            targetRPM = state.targetRPM.rounded()
            self.requestedRPM = requestedRPM?.rounded()
            self.commandedRPM = commandedRPM?.rounded()
            minimumRPM = state.limits.minimum.rounded()
            maximumRPM = state.limits.maximum.rounded()
            quietLimitRPM = quietCeiling.map { state.limits.rpm(forDemand: $0).rounded() }
            mode = switch state.mode {
            case .automatic: "automatic"
            case .system: "system"
            case .forced: "forced"
            case .unrecognized: "unrecognized"
            }
            check = switch verdict {
            case nil: nil
            case .pending: "pending"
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

    /// A moment at which the fans or the session changed hands.
    public struct Transition: Codable, Hashable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// A session began. macOS still has the fans.
            case armed
            case tookOver
            /// macOS has the fans again, confirmed by reading them twice.
            case returned
            /// Windlet let go, and a fan was forced again before the return was confirmed. Only earlier
            /// versions of the service send this. They took it for proof of another app.
            case takenByOthers
            case returnFailed
            /// The session ended while Windlet did not have the fans.
            case ended
        }

        /// The same in every report that mentions this moment.
        public var id: Int
        public var kind: Kind
        /// Why it happened.
        public var reason: Message
        public var secondsAgo: Double

        public init(id: Int, kind: Kind, reason: Message, secondsAgo: Double) {
            self.id = id
            self.kind = kind
            self.reason = reason
            self.secondsAgo = secondsAgo
        }
    }

    public struct Release: Codable, Hashable, Sendable {
        public var reason: Message
        public var isFault: Bool
        /// After a return: both fans reported automatic mode twice in a row. If Windlet did not have
        /// the fans: they reported it when the session ended.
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
    /// Absent unless every required sensor could be read; see `coverage`.
    public var hottest: GroupReading?
    public var groups: [GroupReading]
    /// How many of the required sensors gave a usable reading.
    public var coverage: SensorCoverage?
    public var fans: [Fan]
    /// Whether the latest reading found every fan at the speed Windlet decided on last. Absent while
    /// Windlet does not have the fans. A phase says what Windlet wants, and this says whether it is so.
    public var areSpeedsReached: Bool?
    public var thermalPressure: ThermalPressure
    public var powerSource: PowerSource
    public var session: Session?
    /// Empty when fan control is available.
    public var controlBlockers: [Message]
    public var lastRelease: Release?
    /// The latest changes of hands, oldest first.
    public var transitions: [Transition]
    /// Changes whenever earlier messages must no longer count: when the service starts, at every
    /// explicit return to System and when the Mac wakes up. A request to start and every sign of life
    /// carry the value the app saw last. Only the app gets to see it.
    public var epoch: UInt64?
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
        coverage: SensorCoverage? = nil,
        fans: [Fan] = [],
        areSpeedsReached: Bool? = nil,
        thermalPressure: ThermalPressure = .nominal,
        powerSource: PowerSource = .unknown,
        session: Session? = nil,
        controlBlockers: [Message] = [],
        lastRelease: Release? = nil,
        transitions: [Transition] = [],
        epoch: UInt64? = nil,
        ageInSeconds: Double? = nil
    ) {
        self.source = source
        self.phase = phase
        self.authority = authority
        self.message = message
        self.host = host
        self.hottest = hottest
        self.groups = groups
        self.coverage = coverage
        self.fans = fans
        self.areSpeedsReached = areSpeedsReached
        self.thermalPressure = thermalPressure
        self.powerSource = powerSource
        self.session = session
        self.controlBlockers = controlBlockers
        self.lastRelease = lastRelease
        self.transitions = transitions
        self.epoch = epoch
        self.ageInSeconds = ageInSeconds
    }

    public var isControlAvailable: Bool { controlBlockers.isEmpty }

    /// True only when the fans themselves say macOS has them.
    public var isSystemConfirmed: Bool { authority == .macOS }

    /// What a person can still do when the fans do not go back. Less work helps whatever the fans do.
    public static let unconfirmedAdvice =
        "End heavy work and try again. If that does not help, save your work and shut the Mac down."

    /// The same for this very state, if more is known about it.
    public var returnAdvice: String { phase == .unconfirmed ? message.text : Self.unconfirmedAdvice }
}

extension KeyedDecodingContainer {
    /// Used by the decoder of `StatusReport`: the service of an earlier version does not send this list.
    func decode(_ type: [StatusReport.Transition].Type, forKey key: Key) throws -> [StatusReport.Transition] {
        try decodeIfPresent(type, forKey: key) ?? []
    }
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
