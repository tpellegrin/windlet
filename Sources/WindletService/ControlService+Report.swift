import WindletCore

extension ControlService {
    func publish() {
        board.publish(makeReport(), takenAt: telemetry.takenAt, request: pendingRequest)
    }

    private func makeReport() -> StatusReport {
        let authority = authority()
        return StatusReport(
            source: configuration.source,
            phase: phase(),
            authority: authority,
            message: message(authority: authority),
            host: configuration.host,
            hottest: telemetry.hottest,
            groups: telemetry.groups,
            fans: telemetry.fans.map { state in
                let held = heldFans.first { $0.verifier.fan.id == state.id }
                return StatusReport.Fan(state: state, commandedRPM: held?.verifier.commandedRPM, verdict: held?.verdict)
            },
            thermalPressure: conditions.pressure,
            powerSource: conditions.power,
            session: session.map { session in
                StatusReport.Session(
                    configuredTarget: session.policy.targetCelsius,
                    effectiveTarget: heldFans.isEmpty ? nil : lastDecision?.effectiveTarget,
                    style: session.policy.style,
                    runsOnBattery: session.policy.runsOnBattery,
                    secondsRemaining: session.endsAt.map { max(0, $0.since(clock.now()).inSeconds.rounded()) }
                )
            },
            controlBlockers: blockers().map(StatusReport.Message.init),
            lastRelease: lastRelease.map {
                StatusReport.Release(
                    reason: StatusReport.Message($0.reason),
                    isFault: $0.reason.isFault,
                    isConfirmed: $0.isConfirmed
                )
            }
        )
    }

    private var heldFans: [HeldFan] {
        if case .holding(let fans) = control { return fans }
        return []
    }

    private func phase() -> StatusReport.Phase {
        switch control {
        case .returning: .returning
        case .unconfirmed: .unconfirmed
        case .holding where lastDecision?.isProtective == true: .protecting
        case .holding: hasVerifiedTakeover ? .active : .takingOver
        case .none where session != nil: .waiting
        case .none: telemetry.fans.isEmpty ? .unavailable : .system
        }
    }

    /// Judged from the modes just read. "macOS" is claimed only when every fan says so.
    private func authority() -> StatusReport.Authority {
        switch control {
        case .holding: return .windlet
        case .returning: return .returning
        case .unconfirmed: return .unconfirmed
        case .none: break
        }
        let isIncomplete = telemetry.problems.contains {
            switch $0 {
            case .readFailed, .fanUnreadable, .fanCountChanged, .late, .outdated, .outOfOrder: true
            default: false
            }
        }
        guard !telemetry.fans.isEmpty, !isIncomplete else { return .unknown }
        if telemetry.fans.contains(where: { $0.mode == .forced }) { return .otherController }
        return telemetry.fans.allSatisfy { $0.mode == .automatic } ? .macOS : .unknown
    }

    private func message(authority: StatusReport.Authority) -> StatusReport.Message {
        switch control {
        case .returning:
            return StatusReport.Message(code: "returning", text: "Waiting for both fans to confirm the return.")
        case .unconfirmed:
            return StatusReport.Message(code: "handoff-unconfirmed", text: StatusReport.unconfirmedAdvice)
        case .none, .holding:
            break
        }
        if let lastDecision { return StatusReport.Message(lastDecision.reason) }
        if isAsleep { return StatusReport.Message(code: "asleep", text: "Paused for sleep.") }
        switch authority {
        case .macOS:
            return StatusReport.Message(code: "system", text: "macOS controls the fans.")
        case .otherController:
            return StatusReport.Message(DecisionReason.otherController)
        default:
            let problem = telemetry.problems.first?.summary ?? "The fans could not be read."
            return StatusReport.Message(code: "unavailable", text: problem)
        }
    }
}
