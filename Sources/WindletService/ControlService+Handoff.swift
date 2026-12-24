import WindletCore

/// The return of the fans to macOS, tracked until the fans themselves confirm it.
struct Handoff {
    let fans: [FanID]
    let startedAt: MonotonicInstant
    var attempts = 0
    var lateAttempts = 0
    /// Fans that have reported automatic mode since Windlet let go of them.
    var returned: Set<FanID> = []
    /// Since when every look has found every fan in automatic mode.
    var automaticSince: MonotonicInstant?
    var nextStep: MonotonicInstant
}

extension ControlService {
    func beginHandoff(of fans: [FanID]) {
        let now = clock.now()
        advance(Handoff(fans: fans, startedAt: now, nextStep: now))
    }

    func continueHandoff() {
        switch control {
        case .returning(let handoff): advance(handoff)
        case .unconfirmed(let handoff): watch(handoff)
        case .none, .holding: break
        }
    }

    /// Someone asked again after every attempt was used up. Start over with a fresh set.
    func retryHandoff() {
        guard case .unconfirmed(let handoff) = control else { return }
        beginHandoff(of: handoff.fans)
    }

    /// A previous instance may have died with the fans in its hands. Return them, and nothing more:
    /// the session that owned them is gone.
    func recoverPreviousOwnership() {
        needsRecovery = false
        guard writer != nil else { return }
        let fans: [FanID]
        switch records.load() {
        case .none:
            return
        case .record(let record) where record.bootSession != configuration.bootSession:
            // From an earlier boot. Whatever state the fans are in now is not Windlet's doing.
            clearRecord()
            return
        case .record(let record):
            fans = record.fans
        case .unreadable:
            // Windlet may have had the fans, so all of them are asked, as soon as they can be found.
            guard let inventory else {
                needsRecovery = true
                return
            }
            fans = inventory.fans.map(\.id)
        }

        // If macOS already has every fan there is nothing to write.
        if fans.allSatisfy({ (try? reader.mode(of: $0)) == .automatic }) {
            clearRecord()
            return
        }
        lastRelease = (.recoveredAfterRestart, isConfirmed: false)
        log(.releasing(.recoveredAfterRestart))
        beginHandoff(of: fans)
    }

    /// One step: write to every fan that has not come back yet, then ask all of them.
    private func advance(_ previous: Handoff) {
        guard clock.now() >= previous.nextStep else { return }
        var handoff = previous
        letGo(&handoff)
        if let outcome = check(&handoff) { return finish(handoff, outcome) }

        let now = clock.now()
        let needsOnlyAnotherLook = handoff.returned.count == handoff.fans.count
        let isOutOfTime = now.since(handoff.startedAt) >= configuration.handoffDeadline
        if needsOnlyAnotherLook, !isOutOfTime {
            handoff.nextStep = now + configuration.recheck
        } else if !needsOnlyAnotherLook, handoff.attempts <= configuration.handoffRetries.count {
            handoff.nextStep = now + configuration.handoffRetries[handoff.attempts - 1]
        } else {
            reportUnconfirmed(handoff)
            return
        }
        control = .returning(handoff)
    }

    private func letGo(_ handoff: inout Handoff) {
        var hasWritten = false
        for fan in handoff.fans where !handoff.returned.contains(fan) {
            // Failures are expected here and answered by the next attempt. One stubborn fan must
            // not keep the other from being returned.
            try? writer?.returnToAutomatic(fan)
            heartbeat.beat()
            hasWritten = true
        }
        if hasWritten { handoff.attempts += 1 }
    }

    /// Report the fault and make sure nothing takes over again on its own.
    private func reportUnconfirmed(_ previous: Handoff) {
        var handoff = previous
        log(.handoffUnconfirmed(attempts: handoff.attempts))
        handoff.nextStep = clock.now() + configuration.lateRetryInterval
        control = .unconfirmed(handoff)
        session = nil
    }

    /// The fault stays visible while this keeps looking, and occasionally tries again. After the
    /// last late attempt it only looks. If macOS gets the fans back some other way, it says so.
    private func watch(_ previous: Handoff) {
        var handoff = previous
        if clock.now() >= handoff.nextStep, handoff.lateAttempts < configuration.lateRetryLimit {
            letGo(&handoff)
            handoff.lateAttempts += 1
            handoff.nextStep = clock.now() + configuration.lateRetryInterval
        }
        if let outcome = check(&handoff) { finish(handoff, outcome) } else { control = .unconfirmed(handoff) }
    }

    private enum HandoffOutcome { case confirmed, takenByOthers }

    /// Reads every fan's mode. Confirmed means that two looks in a row, some time apart, have found
    /// all of them in automatic mode. Nil means that it is too early to say.
    private func check(_ handoff: inout Handoff) -> HandoffOutcome? {
        let modes = handoff.fans.map { fan in (fan, try? reader.mode(of: fan)) }
        for (fan, mode) in modes where mode == .automatic { handoff.returned.insert(fan) }
        guard handoff.returned.count == handoff.fans.count else {
            handoff.automaticSince = nil
            return nil
        }
        // A fan that came back and is forced again belongs to someone else now. Windlet's part is
        // done, and writing once more would be competing.
        if modes.contains(where: { $0.1 == .forced }) { return .takenByOthers }
        // A mode that cannot be read, or not understood, proves nothing either way.
        guard modes.allSatisfy({ $0.1 == .automatic }) else {
            handoff.automaticSince = nil
            return nil
        }
        // Two looks count only if they are apart. The firmware may change its mind in between.
        let now = clock.now()
        let since = handoff.automaticSince ?? now
        handoff.automaticSince = since
        return now.since(since) >= configuration.recheck ? .confirmed : nil
    }

    private func finish(_ handoff: Handoff, _ outcome: HandoffOutcome) {
        control = .none
        hasVerifiedTakeover = false
        lastDecision = nil
        isInventoryStale = true
        lastRelease?.isConfirmed = outcome == .confirmed
        clearRecord()
        switch outcome {
        case .confirmed:
            log(.handoffConfirmed(after: clock.now().since(handoff.startedAt), attempts: handoff.attempts))
        case .takenByOthers:
            log(.fansTakenAfterReturn)
        }
    }

    private func clearRecord() {
        do { try records.clear() } catch { log(.recordClearFailed) }
    }
}
