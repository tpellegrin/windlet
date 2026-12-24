import Testing
@testable import WindletCore
@testable import WindletSimulation

/// macfan adjusted its own gain while running. Windlet uses fixed gains. This compares the two on
/// the same simulated heat, noise and ramp limits, so the choice rests on something checkable.
///
/// `MacfanTuner` is ported from `AutoTuner` in macfan's src/control.rs (MIT, © 2026 Jeamee). It
/// exists only in this test.
@Suite struct SelfTuningComparisonTests {
    struct MacfanTuner {
        private var samples: [(at: Double, error: Double)] = []
        private var sluggishSince: Double?

        /// Returns the new proportional gain.
        mutating func update(error: Double, isSaturated: Bool, now: Double, gain: Double) -> Double {
            samples.append((now, error))
            samples.removeAll { now - $0.at > 300 }

            var flips = 0
            var lastSign = 0.0
            for sample in samples where sample.error != 0 {
                let sign = sample.error > 0 ? 1.0 : -1
                if lastSign != 0, sign != lastSign { flips += 1 }
                lastSign = sign
            }
            let errors = samples.map(\.error)
            if flips >= 6, errors.max()! - errors.min()! > 1.5 {
                samples = []
                sluggishSince = nil
                return max(gain * 0.85, 0.02)
            }
            guard abs(error) > 2, !isSaturated else {
                sluggishSince = nil
                return gain
            }
            let since = sluggishSince ?? now
            sluggishSince = since
            guard now - since >= 300 else { return gain }
            samples = []
            sluggishSince = nil
            return min(gain * 1.10, 0.20)
        }
    }

    struct Load {
        var name: String
        /// Seconds, CPU watts, GPU watts, burst watts.
        var phases: [(Double, Double, Double, Double)]
    }

    struct Outcome {
        var gain = 0.08
        /// Degrees above target, summed over time, per hour.
        var excess = 0.0
        var worst = 0.0
    }

    static let loads = [
        Load(name: "steady GPU", phases: [(7200, 8, 38, 4)]),
        Load(name: "bursty builds", phases: [(7200, 24, 6, 16)]),
        Load(name: "alternating", phases: (0..<12).map { $0.isMultiple(of: 2) ? (600, 8, 34, 6) : (600, 12, 52, 10) }),
    ]

    static func run(_ load: Load, seed: UInt64, isTuned: Bool) -> Outcome {
        var plant = ThermalModel(seed: seed, speed: 1)
        var outcome = Outcome()
        var controller = DemandController(gains: DemandController.Gains())
        controller.start(atDemand: 0.1, error: 0)
        var tuner = MacfanTuner()
        var speed = 0.1 // As a fraction of the range. The fan itself follows with some lag.
        var written = 0.1
        var now = 0.0
        for (seconds, cpu, gpu, burst) in load.phases {
            plant.cpuWatts = cpu
            plant.gpuWatts = gpu
            plant.burstWatts = burst
            for _ in 0..<Int(seconds / 2) {
                for _ in 0..<8 {
                    speed += (written - speed) * 0.25 / 1.2
                    plant.advance(by: 0.25, airflow: 0.28 + 0.72 * speed)
                }
                now += 2
                let error = max(plant.cpu, plant.gpu) + plant.noise(0.35) - 70
                let demand = controller.update(error: error, elapsed: .seconds(2))
                if abs(demand - written) * 3849 >= 50 { written = demand }
                if isTuned {
                    let gain = tuner.update(
                        error: error, isSaturated: demand <= 0 || demand >= 1, now: now, gain: outcome.gain
                    )
                    if gain != outcome.gain {
                        outcome.gain = gain
                        var gains = DemandController.Gains()
                        gains.proportional = gain
                        controller = DemandController(gains: gains)
                        controller.start(atDemand: demand, error: error)
                    }
                }
                if now > 600 {
                    outcome.excess += max(0, error) * 2 / 3600
                    outcome.worst = max(outcome.worst, error)
                }
            }
        }
        return outcome
    }

    /// The tuner takes load changes and sensor noise for oscillation and keeps lowering its gain.
    /// It does change the fan speed less often, but lets the Mac run hotter to get there.
    @Test(arguments: [1, 2])
    func selfTuningLosesOnChangingLoads(seed: UInt64) {
        for load in Self.loads.dropFirst() {
            let fixed = Self.run(load, seed: seed, isTuned: false)
            let tuned = Self.run(load, seed: seed, isTuned: true)
            #expect(tuned.gain <= 0.03, "ratcheted down from 0.08 on \(load.name)")
            #expect(tuned.excess > fixed.excess, "\(load.name)")
            #expect(tuned.worst > fixed.worst, "\(load.name)")
        }
    }
}
