import Testing
@testable import WindletCore

@Suite struct AdaptiveEngineTests {
    // MARK: - Taking over

    @Test func takesOverOnlyAfterSustainedHeat() throws {
        let mac = EngineHarness()
        let seconds = try #require(mac.secondsUntilTakeover(cpu: 80))
        #expect((20...24).contains(seconds))
    }

    @Test(arguments: [40.0, 69, 72.5])
    func staysAwayBelowTheStartingPoint(celsius: Double) {
        let mac = EngineHarness()
        #expect(mac.secondsUntilTakeover(cpu: celsius) == nil)
        #expect(mac.step(cpu: celsius).reason == .belowTarget(startsAt: 73))
    }

    @Test func coolingDownInBetweenStartsTheWaitAgain() {
        let mac = EngineHarness()
        for _ in 0..<8 { mac.step(cpu: 80) }
        for _ in 0..<8 { mac.step(cpu: 50) }
        for _ in 0..<8 { mac.step(cpu: 80) }
        #expect(mac.commanded == nil)
    }

    @Test func startsFromTheCoolingThatIsAlreadyThere() throws {
        let mac = EngineHarness()
        mac.automaticRPM = 4000
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        #expect(try #require(mac.commanded).allSatisfy { $0 >= 3999 })
    }

    @Test func usesWhicheverGroupIsHotter() {
        let mac = EngineHarness()
        for _ in 0..<15 { mac.step(cpu: 45, gpu: 82) }
        #expect(mac.commanded != nil)
    }

    @Test func leavesFansAloneWhenAnyoneElseMayHaveThem() {
        for mode in [FanMode.forced, .unrecognized(3)] {
            let mac = EngineHarness()
            mac.modes = [.automatic, mode]
            #expect(mac.secondsUntilTakeover(cpu: 90) == nil)
        }
    }

    @Test func anExtremeReadingShortensTheWaitButDoesNotSkipIt() throws {
        let mac = EngineHarness()
        let seconds = try #require(mac.secondsUntilTakeover(cpu: 97))
        #expect((4...6).contains(seconds))
        #expect(mac.commanded == [5348, 5776])
    }

    @Test(arguments: [
        TelemetryProblem.readFailed(.unavailable), .outdated, .late, .outOfOrder, .lostGroup(.cpu), .lostGroup(.gpu),
        .missingSensors(["Tp01"]), .implausible(["Tg05"]), .frozen(["Tp01"]), .fanUnreadable([FanID(0)]),
        .fanCountChanged(expected: 2, found: 1), .unknownSensors,
    ])
    func anyProblemPreventsTakingOver(problem: TelemetryProblem) {
        let mac = EngineHarness()
        mac.problems = [problem]
        #expect(mac.secondsUntilTakeover(cpu: 90) == nil)
        #expect(mac.step(cpu: 90).reason == .incompleteTelemetry(problem))
    }

    @Test(arguments: [PowerSource.battery, .unknown])
    func anythingButTheAdapterCountsAsBattery(power: PowerSource) {
        let mac = EngineHarness()
        mac.power = power
        #expect(mac.secondsUntilTakeover(cpu: 90) == nil)
    }

    // MARK: - Holding

    @Test func noiseAroundTheTargetRarelyCausesAWrite() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 78))
        for _ in 0..<15 { mac.step(cpu: 78) }
        for _ in 0..<120 { mac.step(cpu: 70) }
        let writes = mac.writes
        for index in 0..<300 { mac.step(cpu: 70 + (index.isMultiple(of: 2) ? 0.3 : -0.3)) }
        #expect(mac.writes - writes <= 5, "in ten minutes")
    }

    @Test func theFansHoldTheirSpeedAfterABurst() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        for _ in 0..<60 { mac.step(cpu: 70) }
        let before = try #require(mac.commanded)
        for _ in 0..<2 { mac.step(cpu: 78) }
        var highest = try #require(mac.commanded)
        #expect(highest[0] > before[0])
        for _ in 0..<8 {
            mac.step(cpu: 69)
            let speeds = try #require(mac.commanded)
            #expect(speeds[0] >= highest[0] && speeds[1] >= highest[1], "nothing falls for 20 seconds after a rise")
            highest = speeds
        }
    }

    @Test func bothFansChangeTogether() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        for index in 0..<400 {
            let before = try #require(mac.commanded)
            mac.step(cpu: 72 + Double(index * 31 % 9))
            let after = try #require(mac.commanded)
            #expect((before[0] != after[0]) == (before[1] != after[1]))
        }
    }

    @Test func eachFanIsDrivenWithinItsOwnRange() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        for _ in 0..<10 { mac.step(cpu: 80) }
        let speeds = try #require(mac.commanded)
        let demands = [FanLimits.first.demand(forRPM: speeds[0]), FanLimits.second.demand(forRPM: speeds[1])]
        #expect(abs(demands[0] - demands[1]) < 0.02)
        #expect(speeds[1] > speeds[0], "same demand, different range")
    }

    @Test func aLongPauseEndsControlInsteadOfContinuing() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        #expect(mac.step(11, cpu: 80).releaseReason == .timeGap)
    }

    @Test func aPolicyChangeDoesNotKickTheFans() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        for _ in 0..<20 { mac.step(cpu: 76) }
        let before = try #require(mac.commanded)
        mac.policy = try AdaptivePolicy(targetCelsius: 85)
        mac.step(cpu: 76)
        #expect(abs(try #require(mac.commanded)[0] - before[0]) < 200)
    }

    // MARK: - Doubt

    @Test func aGlitchHoldsAndAPersistentProblemReleases() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        let speeds = mac.commanded
        mac.problems = [.lostGroup(.cpu)]
        // The remaining readings are cool. That must not count as cooling.
        #expect(mac.step(0.5, cpu: 32, gpu: 32).action == .hold)
        #expect(mac.step(0.5, cpu: 32, gpu: 32).action == .hold)
        #expect(mac.commanded == speeds)
        #expect(mac.step(0.5, cpu: 32, gpu: 32).releaseReason == .telemetry(.lostGroup(.cpu)))
    }

    @Test func manyQuickSamplesDoNotTurnAGlitchIntoAFault() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        mac.problems = [.missingSensors(["Tp01"])]
        for _ in 0..<20 { #expect(mac.step(0.04, cpu: 80).action == .hold) }
    }

    @Test func aFailedFanEndsControlAtOnce() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        #expect(mac.step(cpu: 80, verdict: .suspect(.modeNotAccepted)).action == .hold)
        #expect(
            mac.step(cpu: 80, verdict: .failed(.controlReclaimed)).releaseReason
                == .fan(FanID(0), .controlReclaimed)
        )
    }

    // MARK: - Protection

    @Test func protectionIgnoresDeadbandRampAndStyle() throws {
        for style in ResponseStyle.allCases {
            let mac = EngineHarness(style: style)
            _ = try #require(mac.secondsUntilTakeover(cpu: 74))
            mac.pressure = .serious
            mac.step(0.5, cpu: 74)
            #expect(mac.commanded == [5348, 5776])
        }
    }

    @Test func protectionOutlivesItsCause() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        mac.step(cpu: 96)
        // 82 °C is below the 85 °C trigger but inside the hysteresis band.
        for _ in 0..<30 { mac.step(cpu: 82) }
        #expect(mac.commanded == [5348, 5776])
        for _ in 0..<4 { mac.step(cpu: 68) }
        #expect(mac.commanded == [5348, 5776])
        for _ in 0..<30 { mac.step(cpu: 68) }
        #expect(try #require(mac.commanded)[0] < 5348)
    }

    @Test func protectionWinsOverAMissedSample() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        mac.problems = [.late]
        mac.pressure = .critical
        mac.step(0.5, cpu: 74)
        #expect(mac.commanded == [5348, 5776])
    }

    // MARK: - Handing back

    @Test func handsBackAfterCoolingDown() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        for _ in 0..<20 { mac.step(cpu: 80) }
        let seconds = try #require(mac.secondsUntilRelease(cpu: 50))
        // Up to about a minute of ramping down, then a minute at minimum speed.
        #expect((60...180).contains(seconds))
    }

    @Test func handsBackWhenMinimumSpeedHasBeenEnough() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        // 68 °C is not cool, but the fans have nothing left to do that macOS would not.
        let seconds = try #require(mac.secondsUntilRelease(cpu: 68))
        #expect((300...500).contains(seconds))
    }

    @Test func returningQuicklyMakesTheNextStayLonger() throws {
        let mac = EngineHarness()
        var stays: [Double] = []
        for _ in 0..<4 {
            _ = try #require(mac.secondsUntilTakeover(cpu: 76))
            stays.append(try #require(mac.secondsUntilRelease(cpu: 55)))
        }
        #expect(zip(stays, stays.dropFirst()).allSatisfy { $0 < $1 }, "\(stays)")
        #expect(try #require(stays.last) >= 480)
    }

    @Test func pausesBeforeTakingOverAgain() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        _ = try #require(mac.secondsUntilRelease(cpu: 55))
        #expect(try #require(mac.secondsUntilTakeover(cpu: 80)) >= 60)
    }

    // MARK: - Determinism

    @Test func theSameInputsGiveTheSameDecisions() {
        func run() -> [Decision] {
            let mac = EngineHarness()
            return (0..<500).map { mac.step(cpu: 60 + Double($0 * 7919 % 31)) }
        }
        #expect(run() == run())
    }
}
