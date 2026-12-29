import Testing
@testable import WindletCore

@Suite struct FanVerifierTests {
    private func state(_ actual: Double, target: Double, mode: FanMode = .forced) -> FanState {
        FanState(id: FanID(0), limits: .first, mode: mode, actualRPM: actual, targetRPM: target)
    }

    private func verifier(from rpm: Double, commanding target: Double) -> FanVerifier {
        var verifier = FanVerifier(fan: .first, initialRPM: rpm, at: .seconds(0))
        verifier.didCommand(target, at: .seconds(0))
        return verifier
    }

    /// Speeds measured on a MacBookPro18,2, about a second apart, while its target went from 1,520
    /// to 4,803 RPM.
    @Test func acceptsASpinUpMeasuredOnTheReferenceMac() {
        var verifier = verifier(from: 1520, commanding: 4803)
        for (second, rpm) in [1894.0, 4178, 4607, 4738, 4778].enumerated() {
            let verdict = verifier.evaluate(state(rpm, target: 4803), now: .seconds(Double(second + 1)))
            #expect(verdict == (second < 2 ? .settling : .verified))
        }
        #expect(verifier.evaluate(state(4790, target: 4803), now: .seconds(60)) == .verified)
    }

    @Test func aFanThatStandsStillFailsAfterTheSettlingTime() {
        var verifier = verifier(from: 0, commanding: 3000)
        var failedAt: Double?
        for second in stride(from: 0.5, through: 20, by: 0.5) {
            if case .failed(.speedMismatch) = verifier.evaluate(state(0, target: 3000), now: .seconds(second)) {
                failedAt = failedAt ?? second
            }
        }
        #expect(failedAt == 11)
    }

    @Test func aMovingTargetCannotHideAStuckFan() {
        var verifier = verifier(from: 1500, commanding: 1600)
        var hasFailed = false
        for second in 1...40 {
            let target = min(1600 + Double(second) * 100, 5348)
            verifier.didCommand(target, at: .seconds(Double(second)))
            if case .failed = verifier.evaluate(state(1500, target: target), now: .seconds(Double(second) + 0.5)) {
                hasFailed = true
            }
        }
        #expect(hasFailed)
    }

    @Test func laggingBehindARampIsNormal() {
        var verifier = verifier(from: 1500, commanding: 1500)
        for second in 1...30 {
            let target = min(1500 + Double(second) * 125, 5348)
            verifier.didCommand(target, at: .seconds(Double(second)))
            let actual = max(1500, target - 400)
            let verdict = verifier.evaluate(state(actual, target: target), now: .seconds(Double(second) + 0.5))
            #expect(verdict == .settling || verdict == .verified)
        }
    }

    @Test func targetReadbackIsCheckedOnItsOwn() {
        var verifier = verifier(from: 1500, commanding: 3000)
        // The speed is still fine at this point. Only the target is wrong.
        #expect(verifier.evaluate(state(1500, target: 1500), now: .seconds(0.5)).isSuspect)
        #expect(verifier.evaluate(state(1500, target: 1500), now: .seconds(1)).isSuspect)
        #expect(
            verifier.evaluate(state(1500, target: 1500), now: .seconds(1.5))
                == .failed(.targetNotKept(asked: 3000, reported: 1500))
        )
    }

    @Test func aSingleOddReadingIsForgiven() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(verifier.evaluate(state(1500, target: 1500), now: .seconds(20)) == .verified)
        #expect(verifier.evaluate(state(0, target: 1500), now: .seconds(22)).isSuspect)
        for second in stride(from: 24.0, to: 60, by: 2) {
            #expect(verifier.evaluate(state(1505, target: 1500), now: .seconds(second)) == .verified)
        }
    }

    @Test(arguments: [FanMode.automatic, .system])
    func aFanWithMacOSMeansDifferentThingsBeforeAndAfterTakingOver(mode: FanMode) {
        var new = FanVerifier(fan: .first, initialRPM: 1500, at: .seconds(0))
        #expect(new.evaluate(state(1500, target: 1522, mode: mode), now: .seconds(0.5)) == .suspect(.modeNotAccepted))

        var engaged = verifier(from: 1500, commanding: 1500)
        _ = engaged.evaluate(state(1500, target: 1500), now: .seconds(1))
        #expect(engaged.evaluate(state(1500, target: 1522, mode: mode), now: .seconds(2)) == .failed(.controlReclaimed))
    }

    // MARK: - What counts as verified

    /// However long it has been moving. A target that keeps running ahead is not one it has reached.
    @Test func aMovingFanHasNotArrived() {
        var verifier = verifier(from: 1500, commanding: 1500)
        for second in 1...30 {
            let target = 1500 + Double(second) * 125
            verifier.didCommand(target, at: .seconds(Double(second)))
            let speed = max(1500, target - 700)
            let moving = verifier.evaluate(state(speed, target: target), now: .seconds(Double(second) + 0.5))
            if second > 1 { #expect(moving == .settling, "\(second) s") }
        }
        #expect(verifier.evaluate(state(5100, target: 5250), now: .seconds(33)) == .verified)
    }

    @Test func aNewTargetTakesBackWhatWasVerified() {
        var verifier = verifier(from: 1500, commanding: 3000)
        #expect(verifier.evaluate(state(3000, target: 3000), now: .seconds(5)) == .verified)
        verifier.willCommand(3100)
        verifier.didCommand(3100, at: .seconds(6))
        #expect(verifier.verdict == .settling, "accepted, and nobody has looked since")
        #expect(verifier.evaluate(state(3000, target: 3100), now: .seconds(7)) == .verified)
        verifier.didNotRead()
        #expect(verifier.verdict == .settling)
    }

    /// The fan still does exactly what it was told before.
    @Test func anOldTargetDoesNotVerifyAMissedOne() {
        var verifier = verifier(from: 1500, commanding: 3000)
        #expect(verifier.evaluate(state(3000, target: 3000), now: .seconds(5)) == .verified)
        verifier.willCommand(5000)
        #expect(verifier.didNotCommand(after: .failure(.unavailable), at: .seconds(6)) == nil)
        #expect(verifier.verdict == .pending)
        #expect(verifier.requestedRPM == 5000)
        #expect(verifier.accepted.rpm == 3000)
        #expect(verifier.evaluate(state(3000, target: 3000), now: .seconds(6.5)) == .pending)
    }

    // MARK: - Waiting for a target

    private func miss(_ verifier: inout FanVerifier, at second: Double) -> FanFault? {
        verifier.didNotCommand(after: .failure(.unavailable), at: .seconds(second))
    }

    @Test func threeFailedLooksOverASecondAreEnough() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(miss(&verifier, at: 10) == nil)
        #expect(miss(&verifier, at: 10.5) == nil)
        #expect(miss(&verifier, at: 11) == .targetNotDelivered(isFirst: false, .unavailable))
    }

    /// Many looks within a moment say no more than one.
    @Test func theNumberOfLooksAloneIsNot() {
        var verifier = verifier(from: 1500, commanding: 1500)
        for look in 0..<20 { #expect(miss(&verifier, at: 10 + Double(look) * 0.04) == nil) }
        #expect(miss(&verifier, at: 11) != nil)
    }

    /// Two failed looks are not three. The time alone ends it, whatever happens in between.
    @Test func theWaitCountsFromTheFirstMiss() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(miss(&verifier, at: 10) == nil)
        #expect(verifier.targetDeadline == .seconds(12))
        for tenth in 1..<20 {
            let now = MonotonicInstant.seconds(10 + Double(tenth) / 10)
            verifier.willCommand(1600 + Double(tenth))
            #expect(verifier.evaluate(state(1500, target: 1500), now: now) == .pending)
            #expect(verifier.overdueTarget(at: now) == nil)
        }
        #expect(miss(&verifier, at: 11.99) == nil)
        #expect(verifier.targetDeadline == .seconds(12))
        #expect(verifier.overdueTarget(at: .seconds(12)) == .targetNotDelivered(isFirst: false, .unavailable))
    }

    @Test func onlyAnAcceptedTargetEndsTheWait() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(miss(&verifier, at: 10) == nil)
        #expect(miss(&verifier, at: 10.5) == nil)
        verifier.didCommand(1600, at: .seconds(11))
        #expect(!verifier.isOwedTarget)
        #expect(verifier.overdueTarget(at: .seconds(1000)) == nil)
        // The next one counts from its own beginning.
        #expect(miss(&verifier, at: 20) == nil)
        #expect(verifier.targetDeadline == .seconds(22))
        #expect(miss(&verifier, at: 20.5) == nil)
    }

    /// From the takeover on, before anyone has even tried to send one.
    @Test func theFirstTargetIsOwedFromTheStart() {
        var verifier = FanVerifier(fan: .first, initialRPM: 1500, at: .seconds(5))
        #expect(verifier.isOwedTarget)
        #expect(verifier.verdict == .pending)
        #expect(verifier.overdueTarget(at: .seconds(6.99)) == nil)
        #expect(verifier.overdueTarget(at: .seconds(7)) == .modeNotAccepted, "it never reported forced mode")
        #expect(verifier.evaluate(state(1500, target: 1500), now: .seconds(6)) == .pending)
        #expect(verifier.overdueTarget(at: .seconds(7)) == .targetNotDelivered(isFirst: true, nil))
        #expect(miss(&verifier, at: 7) == .targetNotDelivered(isFirst: true, .unavailable))
    }

    @Test(arguments: [FanMode.automatic, .system])
    func aFanThatIsNotForcedYetIsMerelySlow(mode: FanMode) {
        var new = FanVerifier(fan: .first, initialRPM: 1500, at: .seconds(0))
        #expect(new.didNotCommand(after: .success(mode), at: .seconds(0)) == nil)
        #expect(new.didNotCommand(after: .success(.unrecognized(2)), at: .seconds(0)) == .modeUnrecognized(2))

        var engaged = verifier(from: 1500, commanding: 1500)
        #expect(engaged.didNotCommand(after: .success(mode), at: .seconds(1)) == .controlReclaimed)
    }

    // MARK: - Which way it went

    @Test func onlyAHigherTargetIsARise() {
        var accepted = AcceptedTargets()
        #expect(accepted.direction == .rising && accepted.raisedAt == nil)
        accepted.add(2000, at: .seconds(1))
        #expect(accepted.direction == .rising && accepted.raisedAt == nil, "the first one")
        accepted.add(2100, at: .seconds(2))
        #expect(accepted.raisedAt == .seconds(2))
        accepted.add(2100, at: .seconds(3))
        #expect(accepted.direction == .rising && accepted.raisedAt == .seconds(2), "the same again")
        accepted.add(1900, at: .seconds(4))
        #expect(accepted.direction == .falling && accepted.raisedAt == .seconds(2))
        accepted.add(1900, at: .seconds(5))
        #expect(accepted.direction == .falling && accepted.rpm == 1900)
    }

    // MARK: - Modes

    @Test func anUnknownModeFailsAtOnce() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(
            verifier.evaluate(state(1500, target: 1500, mode: .unrecognized(2)), now: .seconds(1))
                == .failed(.modeUnrecognized(2))
        )
    }
}
