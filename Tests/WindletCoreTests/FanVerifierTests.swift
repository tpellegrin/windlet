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

    @Test func anUnknownModeFailsAtOnce() {
        var verifier = verifier(from: 1500, commanding: 1500)
        #expect(
            verifier.evaluate(state(1500, target: 1500, mode: .unrecognized(2)), now: .seconds(1))
                == .failed(.modeUnrecognized(2))
        )
    }
}

extension FanVerdict {
    fileprivate var isSuspect: Bool {
        if case .suspect = self { true } else { false }
    }
}
