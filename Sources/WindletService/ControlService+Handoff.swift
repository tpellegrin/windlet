import WindletCore

/// The return of the fans to macOS, tracked until the fans themselves confirm it.
struct Handoff {
    /// Empty as long as nobody knows which fans Windlet may have had.
    var fans: [FanID]
    /// When the reason for the return came up. Durations count from here.
    let requestedAt: MonotonicInstant
    let startedAt: MonotonicInstant
    var attempts = 0
    var lateAttempts = 0
    var firstAttemptAt: MonotonicInstant?
    /// Fans this process has asked for automatic mode at least once.
    var released: Set<FanID> = []
    /// Fans that have reported automatic mode. They are not written to again.
    var returned: Set<FanID> = []
    /// When the first of an unbroken row of looks had found every fan in automatic mode.
    var automaticSince: MonotonicInstant?
    /// Whether every fan answered at the last look.
    var isInContact = true
    var nextStep: MonotonicInstant
}

extension ControlService {
    func beginHandoff(of fans: [FanID], since event: MonotonicInstant? = nil) {
        let now = clock.now()
        advance(Handoff(fans: fans, requestedAt: event ?? now, startedAt: now, nextStep: now))
    }

    func continueHandoff() {
        switch control {
        case .returning(let handoff): advance(handoff)
        case .unconfirmed(let handoff): watch(handoff)
        case .none, .holding: break
        }
    }

    /// Someone asked again after every attempt was used up. Start over with a fresh set, for the fans
    /// that are still missing.
    func retryHandoff(since event: MonotonicInstant) {
        guard case .unconfirmed(let previous) = control else { return }
        let now = clock.now()
        var handoff = Handoff(fans: previous.fans, requestedAt: event, startedAt: now, nextStep: now)
        handoff.released = previous.released
        handoff.returned = previous.returned
        advance(handoff)
    }

    /// A previous instance may have died with the fans in its hands. Return them, and nothing more:
    /// the session that owned them is gone.
    ///
    /// This does not depend on being able to write. A service that finds a record and cannot act on it
    /// keeps the record, says so, and refuses new sessions, instead of taking the forced fans for
    /// somebody else's.
    func recoverPreviousOwnership() {
        let fans: [FanID]
        switch records.load() {
        case .none:
            return
        case .record(let record) where record.isFromEarlierBoot(than: configuration.bootSession):
            log(.staleRecordIgnored)
            clearRecord()
            return
        case .record(let record):
            fans = record.fans
        case .unreadable:
            fans = []
        }
        lastRelease = (.recoveredAfterRestart, isConfirmed: false)
        log(.releasing(.recoveredAfterRestart))
        let now = clock.now()
        var handoff = Handoff(fans: fans, requestedAt: now, startedAt: now, nextStep: now)
        // Look before writing. Fans that macOS has already are left alone.
        identifyFans(&handoff)
        _ = check(&handoff)
        advance(handoff)
    }

    /// An unreadable record does not say which fans Windlet had, so it may have been any of them. The
    /// model tells how many there are, even while none can be read.
    private func identifyFans(_ handoff: inout Handoff) {
        guard handoff.fans.isEmpty else { return }
        handoff.fans = ModelProfile.known(for: configuration.host.model)
            .map { (0..<$0.fanCount).map(FanID.init) } ?? inventory?.fans.map(\.id) ?? []
    }

    /// One step: write to every fan that has not come back yet, then ask all of them.
    private func advance(_ previous: Handoff) {
        guard clock.now() >= previous.nextStep else { return }
        var handoff = previous
        letGo(&handoff)
        if let outcome = check(&handoff) { return finish(handoff, outcome) }

        let now = clock.now()
        guard now.since(handoff.startedAt) < configuration.handoffDeadline else { return reportUnconfirmed(handoff) }
        if !handoff.fans.isEmpty, handoff.returned.count == handoff.fans.count {
            // Nothing left to write, only to look once more.
            handoff.nextStep = now + configuration.recheck
        } else if handoff.attempts <= configuration.handoffRetries.count {
            handoff.nextStep = now + configuration.handoffRetries[max(handoff.attempts - 1, 0)]
        } else {
            return reportUnconfirmed(handoff)
        }
        control = .returning(handoff)
    }

    private func letGo(_ handoff: inout Handoff) {
        identifyFans(&handoff)
        let remaining = handoff.fans.filter { !handoff.returned.contains($0) }
        // Not knowing the fans counts as a failed attempt. Otherwise it would go on without an end.
        guard !remaining.isEmpty || handoff.fans.isEmpty else { return }
        handoff.attempts += 1
        guard let writer else { return }
        handoff.firstAttemptAt = handoff.firstAttemptAt ?? clock.now()
        for fan in remaining {
            // Failures are expected here and answered by the next attempt. One stubborn fan must
            // not keep the other from being returned.
            try? writer.returnToAutomatic(fan)
            handoff.released.insert(fan)
            heartbeat.beat()
        }
    }

    /// Report the fault and make sure nothing takes over again on its own.
    private func reportUnconfirmed(_ previous: Handoff) {
        var handoff = previous
        log(.handoffUnconfirmed(attempts: handoff.attempts))
        handoff.nextStep = clock.now() + configuration.lateRetryInterval
        control = .unconfirmed(handoff)
        session = nil
        note(.returnFailed, lastRelease.map { StatusReport.Message($0.reason) } ?? StatusReport.Message(.requested))
    }

    /// The fault stays visible while this keeps looking, and occasionally tries again. After the
    /// last late attempt it only looks. If macOS gets the fans back some other way, it says so.
    private func watch(_ previous: Handoff) {
        var handoff = previous
        var outcome = check(&handoff)
        if handoff.isInContact, !previous.isInContact { tryAgainSoon(&handoff) }
        if outcome == nil, clock.now() >= handoff.nextStep, handoff.lateAttempts < configuration.lateRetryLimit {
            letGo(&handoff)
            handoff.lateAttempts += 1
            handoff.nextStep = clock.now() + configuration.lateRetryInterval
            outcome = check(&handoff)
        }
        if let outcome { finish(handoff, outcome) } else { control = .unconfirmed(handoff) }
    }

    /// What stood in the way is gone. Earlier attempts could not have worked, so there is a new one
    /// without waiting for its turn, even if all the others were used up.
    private func tryAgainSoon(_ handoff: inout Handoff) {
        handoff.nextStep = clock.now()
        handoff.lateAttempts = min(handoff.lateAttempts, configuration.lateRetryLimit - 1)
    }

    func writeAccessReturned() {
        guard case .unconfirmed(var handoff) = control else { return }
        tryAgainSoon(&handoff)
        control = .unconfirmed(handoff)
    }

    private enum HandoffOutcome { case confirmed, takenByOthers }

    /// Reads every fan's mode. Confirmed means that two looks in a row, some time apart, have found
    /// all of them in automatic mode. Nil means that it is too early to say.
    private func check(_ handoff: inout Handoff) -> HandoffOutcome? {
        guard !handoff.fans.isEmpty else { return nil }
        let startedAt = clock.now()
        var modes: [FanID: FanMode] = [:]
        for fan in handoff.fans { modes[fan] = try? reader.mode(of: fan) }
        handoff.isInContact = modes.count == handoff.fans.count
        // These looks are newer than the last full reading, and the next one may take a while.
        telemetry = telemetry.updating(modes: modes)
        for (fan, mode) in modes {
            if mode.belongsToMacOS {
                handoff.returned.insert(fan)
            } else if mode == .forced, !handoff.released.contains(fan) {
                // It looked automatic after a restart, and nobody had touched it yet. This can still be
                // the last command of the previous instance taking effect, so it gets returned.
                handoff.returned.remove(fan)
            }
        }
        guard handoff.returned.count == handoff.fans.count else {
            handoff.automaticSince = nil
            return nil
        }
        // A fan that came back and is forced again belongs to someone else now. Windlet's part is
        // done, and writing once more would be competing.
        if modes.values.contains(.forced) { return .takenByOthers }
        // A mode that cannot be read, or not understood, proves nothing either way.
        guard handoff.fans.allSatisfy({ modes[$0]?.belongsToMacOS == true }) else {
            handoff.automaticSince = nil
            return nil
        }
        // Two looks count only if they are apart. The firmware may change its mind in between.
        guard let since = handoff.automaticSince else {
            handoff.automaticSince = clock.now()
            return nil
        }
        return startedAt.since(since) >= configuration.recheck ? .confirmed : nil
    }

    private func finish(_ handoff: Handoff, _ outcome: HandoffOutcome) {
        control = .none
        hasVerifiedTakeover = false
        lastDecision = nil
        isInventoryStale = true
        lastRelease?.isConfirmed = outcome == .confirmed
        clearRecord()
        let reason = lastRelease.map { StatusReport.Message($0.reason) } ?? StatusReport.Message(.requested)
        let now = clock.now()
        switch outcome {
        case .confirmed:
            log(.handoffConfirmed(
                HandoffTiming(
                    toFirstAttempt: handoff.firstAttemptAt?.since(handoff.requestedAt),
                    toAllAutomatic: (handoff.automaticSince ?? now).since(handoff.requestedAt),
                    toConfirmation: now.since(handoff.requestedAt)
                ),
                attempts: handoff.attempts
            ))
            note(.returned, reason)
        case .takenByOthers:
            log(.fansTakenAfterReturn)
            note(.takenByOthers, reason)
        }
        // Say so right away. The reading that follows may take a while.
        publish()
    }

    private func clearRecord() {
        do { try records.clear() } catch { log(.recordClearFailed) }
    }
}
