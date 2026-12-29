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

    /// Twenty seconds are twenty seconds, and exactly the starting point is hot enough.
    @Test func countsTheWaitDown() {
        let mac = EngineHarness()
        for remaining in stride(from: 20.0, to: 0, by: -2) {
            #expect(mac.step(cpu: 73).reason == .waitingForSustainedHeat(remaining: .seconds(remaining)))
        }
        #expect(mac.step(cpu: 73).reason == .takingOver)
    }

    /// Half a minute below the starting point lies between two warm samples. The filtered temperature
    /// is what counts, so the test looks at where that one crosses the line.
    @Test func aBreakBelowTheStartingPointStartsTheWaitAgain() throws {
        let mac = EngineHarness()
        var filtered: [Double] = []
        var reasons: [DecisionReason] = []
        for celsius in [74.0] + Array(repeating: 71.0, count: 15) + [76.0] {
            reasons.append(mac.step(cpu: celsius).reason)
            filtered.append(try #require(mac.engine.filtered))
        }
        #expect(filtered.map { $0 >= 73 } == [true, true] + Array(repeating: false, count: 14) + [true])
        let crossings = [(1, 73.25), (2, 72.69), (15, 71.04), (16, 73.52)]
        for (index, celsius) in crossings {
            #expect(abs(filtered[index] - celsius) < 0.01, "sample \(index) is \(filtered[index])")
        }
        #expect(reasons[1] == .waitingForSustainedHeat(remaining: .seconds(18)))
        #expect(reasons[2...15].allSatisfy { $0 == .belowTarget(startsAt: 73) })
        #expect(reasons[16] == .waitingForSustainedHeat(remaining: .seconds(20)), "the whole wait is still ahead")
        #expect(mac.commanded == nil)
        #expect(mac.secondsUntilTakeover(cpu: 76) == 20)
    }

    @Test func startsFromTheCoolingThatIsAlreadyThere() throws {
        let mac = EngineHarness()
        mac.automaticRPM = 4000
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        #expect(try #require(mac.commanded).allSatisfy { $0 >= 3999 })
    }

    /// Quiet limits what Windlet adds. It is no reason to cool less than macOS already did.
    @Test func quietKeepsTheCoolingThatIsAlreadyThere() throws {
        let mac = EngineHarness(style: .quiet)
        mac.automaticRPM = 4500
        #expect(FanLimits.first.demand(forRPM: 4500) > AdaptiveTuning().quietCeiling, "more than Quiet usually allows")
        _ = try #require(mac.secondsUntilTakeover(cpu: 80))
        for _ in 0..<100 {
            mac.step(cpu: 80)
            #expect(try #require(mac.commanded).allSatisfy { $0 >= 4499 })
        }
        #expect(mac.step(cpu: 80).reason == .atMaximum, "and does not add to it either")
        #expect(try #require(mac.commanded)[0] <= 4501)
    }

    @Test func usesWhicheverGroupIsHotter() {
        let mac = EngineHarness()
        for _ in 0..<15 { mac.step(cpu: 45, gpu: 82) }
        #expect(mac.commanded != nil)
    }

    @Test func leavesFansAloneWhenAnyoneElseMayHaveThem() {
        for mode in [FanMode.forced, .unrecognized(2)] {
            let mac = EngineHarness()
            mac.modes = [.automatic, mode]
            #expect(mac.secondsUntilTakeover(cpu: 90) == nil)
        }
    }

    @Test func namesTheFanWithAnUnknownMode() {
        let mac = EngineHarness()
        mac.modes = [.automatic, .unrecognized(2)]
        #expect(mac.step(cpu: 90).reason.summary == "Fan 2 reports mode 2, which Windlet does not know.")
    }

    /// Both values mean that macOS has the fan, so neither may make a difference here.
    @Test func restingFansCanBeTakenOverLikeTurningOnes() {
        let resting = EngineHarness(), turning = EngineHarness()
        resting.modes = [.system, .system]
        #expect(resting.secondsUntilTakeover(cpu: 76) == turning.secondsUntilTakeover(cpu: 76))
        #expect(resting.commanded == turning.commanded)
    }

    @Test func anExtremeReadingShortensTheWaitButDoesNotSkipIt() throws {
        let mac = EngineHarness()
        let seconds = try #require(mac.secondsUntilTakeover(cpu: 97))
        #expect((4...6).contains(seconds))
        #expect(mac.commanded == [5348, 5776])
    }

    @Test func ordinaryHeatBeforeAnEmergencyCounts() {
        let mac = EngineHarness()
        for _ in 0..<3 { mac.step(cpu: 76) }
        #expect(mac.step(cpu: 97).reason == .maximumCooling(.extremeTemperature(
            GroupReading(group: .cpu, celsius: 97, key: "Tp01")
        )))
        #expect(mac.commanded == [5348, 5776])
    }

    @Test func anEmergencyThatPassesLeavesTheOrdinaryWait() {
        let mac = EngineHarness()
        #expect(mac.step(cpu: 97).reason == .waitingForSustainedHeat(remaining: .seconds(4)))
        #expect(mac.step(cpu: 76).reason == .waitingForSustainedHeat(remaining: .seconds(18)))
        #expect(mac.secondsUntilTakeover(cpu: 76) == 18)
    }

    @Test func aSpikeAloneChangesNothing() {
        let mac = EngineHarness()
        mac.step(cpu: 97)
        #expect(mac.secondsUntilTakeover(cpu: 60) == nil)
    }

    /// A dip below the starting point begins the ordinary wait anew. Protection does not wait for that,
    /// as long as the Mac never got below the target.
    @Test func aDipDoesNotDelayProtection() throws {
        let mac = EngineHarness()
        mac.step(cpu: 80)
        for _ in 0..<4 { mac.step(cpu: 66) }
        #expect((70..<73).contains(try #require(mac.engine.filtered)))
        #expect(mac.step(cpu: 72).reason == .belowTarget(startsAt: 73))
        mac.step(cpu: 96)
        #expect(mac.commanded == [5348, 5776])

        let cooler = EngineHarness()
        cooler.step(cpu: 80)
        for _ in 0..<5 { cooler.step(cpu: 66) }
        #expect(try #require(cooler.engine.filtered) < 70)
        #expect(cooler.step(cpu: 96).reason == .waitingForSustainedHeat(remaining: .seconds(4)))
        #expect(cooler.commanded == nil)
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

    @Test func theFansSlowDownGraduallyAfterMaximumCooling() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 97))
        var speeds: [Double] = []
        for _ in 0..<120 {
            mac.step(cpu: 67)
            speeds.append(try #require(mac.commanded)[0])
        }
        #expect(speeds.first == 5348, "not in the very moment it gets cooler")
        #expect(zip(speeds, speeds.dropFirst()).allSatisfy { $0 - $1 <= 450 }, "\(speeds)")
        #expect(try #require(speeds.last) < 4000)
    }

    // MARK: - Targets that do not arrive

    /// The service ends such a session within seconds. The engine on its own must not depend on that.
    @Test(arguments: [0, 1], [true, false])
    func aFanWithoutItsTargetsDoesNotKeepTheOtherOneFast(fan: Int, isFromTheStart: Bool) throws {
        let mac = EngineHarness()
        if isFromTheStart { mac.undelivered = [fan] }
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        mac.undelivered = [fan]
        for _ in 0..<30 { mac.step(cpu: 80) }
        let hot = try #require(mac.commanded)[1 - fan]
        #expect(hot > 5000)
        for _ in 0..<60 { mac.step(cpu: 45) }
        #expect(try #require(mac.commanded)[1 - fan] < hot - 1000, "two minutes at 45 °C")
    }

    /// The fans keep their speed for 20 seconds after the last rise that one of them has really made.
    /// Asking for the same speed again and again, because the other one did not get it, does not start
    /// that anew.
    @Test(arguments: [0, 1])
    func aRepeatedTargetIsNotAnotherRise(fan: Int) throws {
        let mac = EngineHarness()
        let maximum = [5348.0, 5776]
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        for _ in 0..<60 where try #require(mac.commanded)[1 - fan] < 0.8 * maximum[1 - fan] { mac.step(cpu: 80) }
        // From here on only one fan goes along to the end.
        mac.undelivered = [fan]
        for _ in 0..<60 where try #require(mac.commanded)[1 - fan] < maximum[1 - fan] { mac.step(cpu: 80) }
        let lastRise = try #require(mac.accepted[1 - fan].raisedAt)
        try #require(lastRise == mac.now)
        try #require(mac.owed == [fan])

        var repetitions = 0
        for seconds in stride(from: 2, through: 40, by: 2) {
            let decision = mac.step(cpu: seconds < 14 ? 80 : 45)
            let demand = try #require(decision.demand)
            #expect((demand == 1) == (seconds < 20), "\(demand), \(seconds) s after the rise")
            guard demand == 1, case .setTargets(let targets) = decision.action else { continue }
            #expect(targets == [FanTarget(fan: fan == 0 ? .first : .second, rpm: maximum[fan])])
            repetitions += 1
        }
        #expect(repetitions == 9, "in every step as long as the maximum is right")
        #expect(mac.accepted[1 - fan].raisedAt == lastRise)
    }

    /// A fan that missed its target gets the one that is right now, and not the one it missed. The other
    /// fan is left alone unless the change is worth it.
    @Test(arguments: [0, 1])
    func aMissedTargetIsReplacedByTheCurrentOne(fan: Int) throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        for _ in 0..<30 { mac.step(cpu: 80) }
        mac.undelivered = [fan]
        let limits = [FanLimits.first, .second]
        var hasLeftTheOtherAlone = false
        for _ in 0..<40 {
            let decision = mac.step(cpu: 45)
            let demand = try #require(decision.demand)
            guard case .setTargets(let targets) = decision.action else { continue }
            for target in targets { #expect(target.rpm == limits[target.fan.id.index].rpm(forDemand: demand)) }
            if mac.owed == [fan], targets.map(\.fan.id.index) == [fan] { hasLeftTheOtherAlone = true }
        }
        #expect(hasLeftTheOtherAlone)
        let missed = try #require(mac.accepted[fan].rpm)
        mac.undelivered = []
        let demand = try #require(mac.step(cpu: 45).demand)
        #expect(mac.accepted[fan].rpm == limits[fan].rpm(forDemand: demand))
        #expect(try #require(mac.accepted[fan].rpm) < missed - 1000)
        #expect(mac.owed.isEmpty)
    }

    /// While one fan waits, the service looks four times as often. The other fan is not to notice any of
    /// that: it gets a new target only when it would have got one anyway.
    @Test(arguments: [0, 1], [78.0, 45])
    func aWaitingFanIsNoReasonToTouchTheOtherOne(fan: Int, cpu: Double) throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        for _ in 0..<5 { mac.step(cpu: 76) }
        mac.undelivered = [fan]
        var changes = 0
        for _ in 0..<160 {
            let (before, isWaiting) = (mac.accepted[1 - fan], mac.owed == [fan])
            let decision = mac.step(0.5, cpu: cpu)
            let demand = try #require(decision.demand)
            guard isWaiting, demand > 0, demand < 1, case .setTargets(let targets) = decision.action,
                  let target = targets.first(where: { $0.fan.id.index == 1 - fan })
            else { continue }
            let change = target.rpm - (try #require(before.rpm))
            let isSameWay = (change > 0) == (before.direction == .rising)
            #expect(abs(change) >= (isSameWay ? 50 : 300), "\(change) RPM at \(mac.now)")
            changes += 1
        }
        #expect(mac.owed == [fan])
        #expect(changes > 0)
    }

    /// The control: with both fans in reach, two cold minutes slow them down.
    @Test func twoColdMinutesSlowTheFansDown() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        for _ in 0..<30 { mac.step(cpu: 80) }
        let hot = try #require(mac.commanded)
        for _ in 0..<60 { mac.step(cpu: 45) }
        let cold = try #require(mac.commanded)
        #expect(cold[0] < hot[0] - 1000 && cold[1] < hot[1] - 1000)
    }

    // MARK: - Handing back

    /// The minute before the return belongs to a Mac that stays cool.
    @Test func warmingUpStartsTheLastMinuteAgain() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        func remaining(cpu: Double) -> Double? {
            guard case .coolingDown(let remaining) = mac.step(cpu: cpu).reason else { return nil }
            return remaining.inSeconds
        }
        while remaining(cpu: 64) == nil { try #require(mac.commanded != nil) }
        for expected in stride(from: 58.0, through: 20, by: -2) { #expect(remaining(cpu: 64) == expected) }
        // Below the target, but no longer clearly below it.
        while try #require(mac.engine.filtered) <= 67 { mac.step(cpu: 69) }
        while try #require(mac.engine.filtered) > 66 { #expect(remaining(cpu: 64) == nil || mac.engine.filtered! <= 66) }
        #expect(remaining(cpu: 64) == 58)
        #expect(mac.commanded != nil)
    }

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

    @Test func theLongerStayHasALimit() throws {
        let mac = EngineHarness()
        var stays: [Double] = []
        for _ in 0..<6 {
            _ = try #require(mac.secondsUntilTakeover(cpu: 76))
            stays.append(try #require(mac.secondsUntilRelease(cpu: 55)))
        }
        #expect(stays[5] == stays[4], "\(stays)")
    }

    @Test func returningQuicklyAlsoDoublesTheTimeAtMinimumSpeed() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        let first = try #require(mac.secondsUntilRelease(cpu: 68))
        _ = try #require(mac.secondsUntilTakeover(cpu: 74))
        let second = try #require(mac.secondsUntilRelease(cpu: 68))
        #expect((290...310).contains(second - first), "\(first), then \(second)")
    }

    @Test func aQuietWhileMakesItForget() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        let first = try #require(mac.secondsUntilRelease(cpu: 55))
        for _ in 0..<300 { mac.step(cpu: 55) }
        // The filtered temperature needs three samples to get there. Then it is only the wait, without a pause.
        #expect(mac.secondsUntilTakeover(cpu: 76) == 26)
        #expect(mac.secondsUntilRelease(cpu: 55) == first)
    }

    @Test func pausesBeforeTakingOverAgain() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        _ = try #require(mac.secondsUntilRelease(cpu: 55))
        #expect(try #require(mac.secondsUntilTakeover(cpu: 80)) >= 60)
    }

    @Test func thePauseDoesNotHoldBackProtection() throws {
        let mac = EngineHarness()
        _ = try #require(mac.secondsUntilTakeover(cpu: 76))
        _ = try #require(mac.secondsUntilRelease(cpu: 55))
        #expect(try #require(mac.secondsUntilTakeover(cpu: 97)) <= 6)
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
