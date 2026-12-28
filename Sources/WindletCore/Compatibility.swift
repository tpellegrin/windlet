/// How this copy of Windlet was built. Fixed at compile time; there is no runtime override.
public enum BuildProfile: String, Codable, Sendable {
    /// Simulation and monitoring only. The default for every ordinary build, including CI.
    case development
    /// A signed build for one operator validating one listed combination with the Mac in front of them.
    case supervisedValidation
    /// A signed build for everyone else. Controls fans only on validated combinations.
    case release

    public static var current: BuildProfile {
        #if WINDLET_RELEASE
        .release
        #elseif WINDLET_SUPERVISED_VALIDATION
        .supervisedValidation
        #else
        .development
        #endif
    }

    public var title: String {
        switch self {
        case .development: "development build"
        case .supervisedValidation: "supervised validation build"
        case .release: "release build"
        }
    }
}

public struct SystemCombination: Hashable, Sendable {
    public let model: String
    public let systemBuild: String

    public init(model: String, systemBuild: String) {
        self.model = model
        self.systemBuild = systemBuild
    }
}

/// Which Mac and macOS combinations may have their fans controlled, and by which kind of build.
public enum Compatibility {
    /// Combinations for which an operator completed the checklist in docs/validation.md.
    ///
    /// Empty on purpose: no physical validation has been done yet, so no release build controls
    /// fans anywhere. Add an entry only together with a completed checklist.
    public static let validated: [SystemCombination] = []

    /// Combinations a supervised validation build may control. Adding one is a reviewed code change.
    public static let supervisedCandidates: [SystemCombination] = [
        SystemCombination(model: "MacBookPro18,2", systemBuild: "26B123"),
    ]

    /// The longest session a supervised validation build grants.
    public static let supervisedSessionLimit: Duration = .seconds(30 * 60)

    public static func blockers(for host: HostIdentity, build: BuildProfile, isSigned: Bool) -> [ControlBlocker] {
        guard build != .development else { return [.developmentBuild] }
        guard isSigned else { return [.unsigned] }
        guard ModelProfile.known(for: host.model) != nil else { return [.unsupportedModel(host.model)] }

        let combination = SystemCombination(model: host.model, systemBuild: host.systemBuild)
        let allowed = build == .supervisedValidation ? validated + supervisedCandidates : validated
        return allowed.contains(combination) ? [] : [.notValidated(model: host.model, systemBuild: host.systemBuild)]
    }
}

/// A reason Windlet will not take over the fans on this Mac right now.
public enum ControlBlocker: Hashable, Sendable {
    case developmentBuild
    case unsigned
    case unsupportedModel(String)
    case notValidated(model: String, systemBuild: String)
    case incompleteSensorMap([String])
    case unexpectedFans(expected: Int, found: Int)
    case hardwareUnavailable(String)
    case legacyController
    /// Without a warning before sleep, the fans could stay at a fixed speed while the Mac sleeps.
    case noSleepWarning
    case serviceStopping
    /// Everything else is in order, but the fan service is not set up or not approved.
    case serviceNotEnabled

    public var code: String {
        switch self {
        case .developmentBuild: "development-build"
        case .unsigned: "unsigned"
        case .unsupportedModel: "unsupported-model"
        case .notValidated: "not-validated"
        case .incompleteSensorMap: "incomplete-sensor-map"
        case .unexpectedFans: "unexpected-fans"
        case .hardwareUnavailable: "hardware-unavailable"
        case .legacyController: "legacy-controller"
        case .noSleepWarning: "no-sleep-warning"
        case .serviceStopping: "service-stopping"
        case .serviceNotEnabled: "service-not-enabled"
        }
    }

    public var summary: String {
        switch self {
        case .developmentBuild:
            "This is a development build. It can monitor and simulate, but not control fans."
        case .unsigned:
            "This copy has no developer signature, so its fan service refuses to run."
        case .unsupportedModel(let model):
            "Windlet has no verified sensor map for \(model)."
        case .notValidated(let model, let build):
            "Fan control has not been validated on \(model) with macOS build \(build)."
        case .incompleteSensorMap(let keys):
            "Required sensors are missing: \(keys.joined(separator: ", "))."
        case .unexpectedFans(let expected, let found):
            "Expected \(expected) fans but found \(found)."
        case .hardwareUnavailable(let detail):
            "The fan hardware could not be reached: \(detail)."
        case .legacyController:
            "The old macfan service is still running. Retire it first; see docs/migration.md."
        case .noSleepWarning:
            "macOS does not tell the fan service when the Mac goes to sleep, so the fans could not be "
                + "returned in time. Quit Windlet, wait a minute and open it again. If that does not help, "
                + "restart the Mac."
        case .serviceStopping:
            "The fan service is stopping."
        case .serviceNotEnabled:
            "The fan service is not set up. Open the Windlet app to set it up."
        }
    }
}
