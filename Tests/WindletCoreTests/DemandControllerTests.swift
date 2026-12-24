import Testing
@testable import WindletCore

/// Behavior carried over from macfan's PI controller, plus what Windlet adds to it.
@Suite struct DemandControllerTests {
    /// macfan's own test: 0.08 per °C, an integral that repeats in 60 s, and a frozen integral when saturated.
    @Test func keepsMacfansGainsAndAntiWindup() {
        var gains = DemandController.Gains()
        gains.risePerSecond = 1000 // macfan ramped separately; remove the ramp to compare the PI part.
        var controller = DemandController(gains: gains)

        #expect(abs(controller.update(error: 5, elapsed: .seconds(0.001)) - 0.4) < 1e-4)
        controller.start(atDemand: 0, error: 5)
        #expect(abs(controller.update(error: 5, elapsed: .seconds(2)) - 0.413_333_333) < 1e-6)

        controller.start(atDemand: 0, error: 20)
        #expect(controller.update(error: 20, elapsed: .seconds(4)) == 1)
        #expect(abs(controller.update(error: 5, elapsed: .seconds(0.001)) - (1 - 0.000_016_25)) < 1e-3, "falls at its own pace")
    }

    /// macfan moved at most +250 and -125 RPM per 2 s step on this fan.
    @Test func keepsMacfansAsymmetricRamp() {
        let limits = FanLimits(minimum: 1499, maximum: 5348)!
        var controller = DemandController()
        controller.start(atDemand: limits.demand(forRPM: 2000), error: 0)
        #expect(abs(limits.rpm(forDemand: controller.update(error: 30, elapsed: .seconds(2))) - 2250) < 1)
        controller.start(atDemand: limits.demand(forRPM: 2000), error: 0)
        #expect(abs(limits.rpm(forDemand: controller.update(error: -30, elapsed: .seconds(2))) - 1875) < 1)
    }

    @Test func dependsOnElapsedTimeRatherThanStepCount() {
        var fast = DemandController()
        var slow = DemandController()
        for _ in 0..<40 { _ = fast.update(error: 1.5, elapsed: .seconds(0.5)) }
        for _ in 0..<10 { _ = slow.update(error: 1.5, elapsed: .seconds(2)) }
        #expect(abs(fast.demand - slow.demand) < 0.005)
    }

    @Test func doesNotWindUpWhileTheRampHoldsItBack() {
        var controller = DemandController()
        for _ in 0..<5 { _ = controller.update(error: 6, elapsed: .seconds(2)) }
        // Still ramping toward 0.48. Once the error is gone, nothing accumulated may push it further.
        let peak = controller.demand
        for _ in 0..<5 { #expect(controller.update(error: 0, elapsed: .seconds(2)) <= peak + 1e-9) }
    }

    @Test func ignoresNonsenseAndBoundsLongSteps() {
        var controller = DemandController()
        controller.start(atDemand: 0.5, error: 0)
        #expect(controller.update(error: .nan, elapsed: .seconds(2)) == 0.5)
        #expect(controller.update(error: .infinity, elapsed: .seconds(2)) == 0.5)
        #expect(controller.update(error: 50, elapsed: .seconds(3600)) <= 0.5 + 0.0325 * 4 + 1e-9)
        #expect(controller.update(error: 50, elapsed: .seconds(-5)) <= 0.63 + 1e-9)
    }

    @Test func startingNeverLowersTheExistingDemand() {
        for error in [0.0, 3, 12, 40] {
            var controller = DemandController()
            controller.start(atDemand: 0.7, error: error)
            #expect(controller.update(error: error, elapsed: .seconds(2)) >= 0.7 - 1e-9)
        }
    }
}
