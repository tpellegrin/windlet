import WindletCore
import WindletXPC

/// Whether windletd may run at all, and whether it may control fans, decided from facts it cannot
/// choose: how it was compiled, how it was signed, who started it and which Mac it is on.
struct LaunchDecision: Equatable {
    struct Facts {
        var build: BuildProfile
        var identity: CodeIdentity?
        var user: UInt32
        var host: HostIdentity
    }

    let identifiers: ServiceIdentifiers
    let team: String
    /// Empty when fan control is allowed. Otherwise the service only answers status requests.
    let blockers: [ControlBlocker]

    static func make(from facts: Facts) -> Result<LaunchDecision, Refusal> {
        guard facts.build != .development else {
            return .failure(Refusal(reason: "this is a development build"))
        }
        guard let identity = facts.identity, let team = identity.team else {
            return .failure(Refusal(reason: "it is not signed by a developer team, so it could not recognize its clients"))
        }
        guard let identifiers = ServiceIdentifiers(program: .service, signedAs: identity.identifier) else {
            return .failure(Refusal(reason: "its signing identifier is not that of a Windlet fan service"))
        }
        guard facts.user == 0 else {
            return .failure(Refusal(reason: "macOS starts it when needed; it cannot be started by hand"))
        }
        let blockers = Compatibility.blockers(for: facts.host, build: facts.build, isSigned: true)
        return .success(LaunchDecision(identifiers: identifiers, team: team, blockers: blockers))
    }

    struct Refusal: Error, Equatable {
        let reason: String
    }
}
