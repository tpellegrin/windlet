import WindletCore

extension ControlService {
    func publish() {
        board.publish(
            makeReport(), takenAt: telemetry.takenAt, request: pendingRequest, hasNothingToWaitFor: hasNothingToWaitFor
        )
    }

    private func makeReport() -> StatusReport {
        let authority = authority()
        let now = clock.now()
        return StatusReport(
            source: configuration.source,
            phase: phase(),
            authority: authority,
            message: message(authority: authority),
            host: configuration.host,
            hottest: telemetry.hottest,
            groups: telemetry.groups,
            coverage: telemetry.coverage,
            fans: telemetry.fans.map { state in
                let held = heldFans.first { $0.fan.id == state.id }
                return StatusReport.Fan(
                    state: state, requestedRPM: held?.requestedRPM, commandedRPM: held?.accepted.rpm,
                    verdict: held?.verdict, quietCeiling: quietCeiling
                )
            },
            areSpeedsReached: heldFans.isEmpty ? nil : heldFans.allSatisfy { $0.verdict == .verified },
            thermalPressure: conditions.pressure,
            powerSource: conditions.power,
            session: session.map { session in
                StatusReport.Session(
                    configuredTarget: session.policy.targetCelsius,
                    effectiveTarget: heldFans.isEmpty ? nil : lastDecision?.effectiveTarget,
                    style: session.policy.style,
                    runsOnBattery: session.policy.runsOnBattery,
                    secondsRemaining: session.endsAt.map { $0.since(now).inSeconds }
                )
            },
            controlBlockers: blockers().map(StatusReport.Message.init),
            lastRelease: lastRelease.map {
                StatusReport.Release(
                    reason: StatusReport.Message($0.reason),
                    isFault: $0.reason.isFault,
                    isConfirmed: $0.isConfirmed
                )
            },
            transitions: transitions.map {
                StatusReport.Transition(
                    id: $0.id, kind: $0.kind, reason: $0.reason, secondsAgo: now.since($0.at).inSeconds
                )
            },
            // A process that only monitors has no session to offer.
            epoch: writer == nil ? nil : epoch
        )
    }

    /// Nil without a quiet session and while maximum cooling overrides it.
    private var quietCeiling: Double? {
        guard session?.policy.style == .quiet, lastDecision?.isProtective != true else { return nil }
        // What macOS does at the next takeover is not known yet, so this is the usual limit until then.
        return isHolding ? engine.quietCeiling : configuration.tuning.quietCeiling
    }

    private var heldFans: [FanVerifier] {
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
    func authority() -> StatusReport.Authority {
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
        return telemetry.fans.allSatisfy(\.mode.belongsToMacOS) ? .macOS : .unknown
    }

    private func message(authority: StatusReport.Authority) -> StatusReport.Message {
        switch control {
        case .returning:
            return StatusReport.Message(code: "returning", text: "Waiting for both fans to confirm the return.")
        case .unconfirmed(let handoff) where !handoff.contested.isEmpty:
            // One look after the other says the same, whether another app has the fan or it never left.
            let isOne = handoff.contested.count == 1
            let names = handoff.contested.map(\.description).joined(separator: " and ")
            return StatusReport.Message(
                code: "handoff-contested",
                text: "\(names) had gone back and \(isOne ? "is" : "are") out again. Another app may have "
                    + "\(isOne ? "it" : "them"), or the return did not last, so Windlet only watches. If another app "
                    + "controls the fans, turn that off. If not, end heavy work and try again. If that does not help, "
                    + "save your work and shut the Mac down."
            )
        case .unconfirmed:
            return StatusReport.Message(code: "handoff-unconfirmed", text: StatusReport.unconfirmedAdvice)
        case .none, .holding:
            break
        }
        if let lastDecision {
            var message = StatusReport.Message(lastDecision.reason)
            // The reason says what Windlet wants. If a fan does not have it yet, say that as well.
            for fan in heldFans where fan.isOwedTarget {
                message.text += " \(fan.fan.id) has not accepted its speed yet."
            }
            return message
        }
        if isAsleep { return StatusReport.Message(code: "asleep", text: "Paused for sleep.") }
        if session?.isOwnerPresent == false {
            return StatusReport.Message(
                code: "waiting-for-app", text: "The Mac just woke up. Adaptive waits until the app reports back."
            )
        }
        switch authority {
        case .macOS:
            return StatusReport.Message(code: "system", text: "macOS controls the fans.")
        case .otherController:
            return StatusReport.Message(DecisionReason.otherController)
        default:
            if let problem = telemetry.problems.first {
                return StatusReport.Message(code: "unavailable", text: problem.summary)
            }
            for fan in telemetry.fans {
                if case .unrecognized(let value) = fan.mode {
                    return StatusReport.Message(DecisionReason.uncertainFanMode(fan.id, value))
                }
            }
            return StatusReport.Message(code: "unavailable", text: "The fans could not be read.")
        }
    }
}
