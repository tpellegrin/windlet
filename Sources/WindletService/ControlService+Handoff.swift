import WindletCore

extension ControlService {
    func beginHandoff(of fans: [FanID], since event: MonotonicInstant? = nil) {
        let now = clock.now()
        advance(Handoff(fans: fans, bootSession: configuration.bootSession, requestedAt: event ?? now, now: now))
    }

    func continueHandoff() {
        switch control {
        case .returning(let handoff): advance(handoff)
        case .unconfirmed(let handoff): watch(handoff)
        case .none, .holding: break
        }
    }

    /// Someone asks for System while a return is still open. Once every attempt was used up, this starts
    /// over with a fresh set for the fans that are still missing.
    ///
    /// - Parameter includingContested: whether that person wants the fans back even from another app.
    func retryHandoff(since event: MonotonicInstant, includingContested: Bool) {
        guard var handoff = control.handoff else { return }
        if includingContested, writer != nil { handoff.askAgain(atMost: configuration.lateRetryLimit) }
        if case .unconfirmed = control {
            handoff.startOver(since: event, now: clock.now())
            advance(handoff)
        } else {
            control = .returning(handoff)
        }
    }

    /// A previous instance may have died with the fans in its hands. Return them, and nothing more:
    /// the session that owned them is gone.
    ///
    /// This does not depend on being able to write. A service that finds a record and cannot act on it
    /// keeps the record, says so, and refuses new sessions, instead of taking the forced fans for
    /// somebody else's.
    func recoverPreviousOwnership() {
        // An unreadable record says neither which fans Windlet had nor which of them it has seen back.
        var record = OwnershipRecord(bootSession: nil, fans: [])
        switch records.load() {
        case .none:
            return
        case .record(let stored) where stored.isFromEarlierBoot(than: configuration.bootSession):
            log(.staleRecordIgnored)
            clearRecord()
            return
        case .record(let stored):
            record = stored
        case .unreadable:
            break
        }
        lastRelease = (.recoveredAfterRestart, isConfirmed: false)
        log(.releasing(.recoveredAfterRestart))
        let now = clock.now()
        var handoff = Handoff(
            fans: record.fans, bootSession: configuration.bootSession ?? record.bootSession,
            cameBack: record.returned ?? [], requestedAt: now, now: now
        )
        // Look before writing. Fans that macOS has already are left alone.
        identifyFans(&handoff)
        _ = look(&handoff)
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
        if look(&handoff) { return finish(handoff) }

        let now = clock.now()
        guard now.since(handoff.startedAt) < configuration.handoffDeadline else { return reportUnconfirmed(handoff) }
        if !handoff.fans.isEmpty, handoff.toReturn.isEmpty {
            // Nothing left to write, only to look. A single look can be wrong, so a fan has to stay out
            // for a moment before anyone is alarmed.
            let isOutForLong = handoff.contestedSince.map { now.since($0) >= configuration.recheck * 2 } ?? false
            if isOutForLong { return reportUnconfirmed(handoff) }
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
        let fans = handoff.toReturn
        // Not knowing the fans counts as a failed attempt. Otherwise it would go on without an end.
        guard !fans.isEmpty || handoff.fans.isEmpty else { return }
        handoff.attempts += 1
        guard let writer else { return }
        handoff.firstAttemptAt = handoff.firstAttemptAt ?? clock.now()
        for fan in fans {
            // Failures are expected here and answered by the next attempt. One stubborn fan must
            // not keep the other from being returned.
            let isAccepted = (try? writer.returnToAutomatic(fan)) != nil
            handoff.didWrite(to: fan, isAccepted: isAccepted)
            heartbeat.beat()
        }
    }

    /// Report the fault and make sure nothing takes over again on its own.
    private func reportUnconfirmed(_ previous: Handoff) {
        var handoff = previous
        log(.handoffUnconfirmed(attempts: handoff.attempts, contested: handoff.contested))
        handoff.nextStep = clock.now() + configuration.lateRetryInterval
        control = .unconfirmed(handoff)
        session = nil
        note(.returnFailed, lastRelease.map { StatusReport.Message($0.reason) } ?? StatusReport.Message(.requested))
    }

    /// The fault stays visible while this keeps looking, and occasionally tries again. After the
    /// last late attempt it only looks. If macOS gets the fans back some other way, it says so.
    private func watch(_ previous: Handoff) {
        var handoff = previous
        var isConfirmed = look(&handoff)
        if handoff.isInContact, !previous.isInContact { tryAgainSoon(&handoff) }
        let hasWork = handoff.fans.isEmpty || !handoff.toReturn.isEmpty
        if !isConfirmed, hasWork, clock.now() >= handoff.nextStep, handoff.lateAttempts < configuration.lateRetryLimit {
            letGo(&handoff)
            handoff.lateAttempts += 1
            handoff.nextStep = clock.now() + configuration.lateRetryInterval
            isConfirmed = look(&handoff)
        }
        if isConfirmed { finish(handoff) } else { control = .unconfirmed(handoff) }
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

    /// Reads every fan's mode. True once the return is confirmed.
    private func look(_ handoff: inout Handoff) -> Bool {
        guard !handoff.fans.isEmpty else { return false }
        let startedAt = clock.now()
        var modes: [FanID: FanMode] = [:]
        for fan in handoff.fans { modes[fan] = try? reader.mode(of: fan) }
        // These looks are newer than the last full reading, and the next one may take a while.
        telemetry = telemetry.updating(modes: modes)
        if handoff.look(modes, from: startedAt, to: clock.now(), apart: configuration.recheck) { return true }
        updateRecord(&handoff)
        return false
    }

    /// A complete reading came in between two looks.
    func compareReadingWithHandoff() {
        guard var handoff = control.handoff else { return }
        var modes: [FanID: FanMode] = [:]
        for fan in telemetry.fans { modes[fan.id] = fan.mode }
        handoff.note(modes, at: clock.now())
        updateRecord(&handoff)
        if case .unconfirmed = control { control = .unconfirmed(handoff) } else { control = .returning(handoff) }
    }

    /// Should this process die, the next one has to know which fans it must not write to. If that cannot
    /// be stored, the record stays as it was, and the next process returns all of them.
    private func updateRecord(_ handoff: inout Handoff) {
        guard handoff.cameBack != handoff.recordedCameBack else { return }
        do {
            try records.save(OwnershipRecord(
                bootSession: handoff.bootSession, fans: handoff.fans, returned: handoff.cameBack.sorted()
            ))
            handoff.recordedCameBack = handoff.cameBack
        } catch {
            if !handoff.hasReportedRecordFailure { log(.recordUpdateFailed) }
            handoff.hasReportedRecordFailure = true
        }
    }

    /// The only way for a return to end, and the only place that forgets who had the fans.
    private func finish(_ handoff: Handoff) {
        control = .none
        hasVerifiedTakeover = false
        lastDecision = nil
        isInventoryStale = true
        lastRelease?.isConfirmed = true
        clearRecord()
        let now = clock.now()
        log(.handoffConfirmed(
            HandoffTiming(
                toFirstAttempt: handoff.firstAttemptAt?.since(handoff.requestedAt),
                toAllAutomatic: (handoff.automaticSince ?? now).since(handoff.requestedAt),
                toConfirmation: now.since(handoff.requestedAt)
            ),
            attempts: handoff.attempts
        ))
        note(.returned, lastRelease.map { StatusReport.Message($0.reason) } ?? StatusReport.Message(.requested))
        // Say so right away. The reading that follows may take a while.
        publish()
    }

    private func clearRecord() {
        do { try records.clear() } catch { log(.recordClearFailed) }
    }
}

extension ControlService.Control {
    var handoff: Handoff? {
        switch self {
        case .returning(let handoff), .unconfirmed(let handoff): handoff
        case .none, .holding: nil
        }
    }
}
