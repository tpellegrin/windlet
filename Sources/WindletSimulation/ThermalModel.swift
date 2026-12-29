import WindletCore

/// Repeatable pseudo-random numbers (SplitMix64), so a seed always gives the same run.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Two hot spots on one heat sink. The constants are invented, not measured.
struct ThermalModel: Sendable {
    var cpuWatts = 3.0
    var gpuWatts = 1.0
    /// CPU heat that comes and goes every couple of seconds, on top of `cpuWatts`.
    var burstWatts = 0.0
    private var burst = 0.0
    private var untilNextBurst = 0.0
    /// When set, the hottest sensor of each group follows these values and the physics are off.
    var pinned: (cpu: Double, gpu: Double)?
    var random: SeededGenerator
    /// How many times faster than the default the heat sink warms up and cools down.
    let speed: Double

    private(set) var sink = 38.0
    private(set) var cpu = 40.0
    private(set) var gpu = 39.0
    private let ambient = 24.0

    init(seed: UInt64, speed: Double) {
        random = SeededGenerator(seed: seed)
        self.speed = speed
    }

    /// - Parameter airflow: average fan speed as a fraction of maximum.
    mutating func advance(by seconds: Double, airflow: Double) {
        untilNextBurst -= seconds
        if untilNextBurst <= 0 {
            burst = burstWatts * Double.random(in: 0...1, using: &random)
            untilNextBurst = Double.random(in: 1...4, using: &random)
        }
        let conductance = 0.45 + 1.7 * airflow
        let heat = cpuWatts + burst + gpuWatts
        sink += (heat - conductance * (sink - ambient)) / 180 * speed * seconds
        cpu += (sink + 0.42 * (cpuWatts + burst) - cpu) * min(1, seconds / 1.5)
        gpu += (sink + 0.20 * gpuWatts - gpu) * min(1, seconds / 2.5)
    }

    mutating func noise(_ amplitude: Double) -> Double {
        // The sum of three uniform numbers is close enough to a bell curve.
        (0..<3).reduce(0) { sum, _ in sum + Double.random(in: -1...1, using: &random) } * amplitude / 1.7
    }
}

extension SimulatedMac.State {
    mutating func advance(by seconds: Double) {
        guard seconds > 0 else { return }
        if fans.contains(where: { $0.mode == 1 }) { forcedTime += .seconds(seconds) }
        clock += .seconds(seconds)

        var remaining = seconds
        while remaining > 1e-9 {
            let step = min(0.25, remaining)
            remaining -= step
            for index in fans.indices { advanceFan(index, by: step) }
            if thermal.pinned == nil {
                let airflow = fans.map { $0.speed / $0.limits.maximum }.reduce(0, +) / Double(fans.count)
                thermal.advance(by: step, airflow: airflow)
            }
        }
        if !faults.isFrozen { refreshReadings() }
    }

    private mutating func advanceFan(_ index: Int, by seconds: Double) {
        if fans[index].mode != 1 {
            // Unless someone forces the fan, the firmware keeps rewriting the target, as on the real Mac.
            fans[index].target = automaticTarget(for: fans[index])
            fans[index].mode = fans[index].target == 0 ? SimulatedMac.Fan.atRest : 0
        }
        if let stuck = faults.stuckSpeed[index] {
            fans[index].speed = stuck
            return
        }
        let target = fans[index].target
        if fans[index].speed < 1, target > 0 {
            fans[index].startDelay += seconds
            guard fans[index].startDelay >= 1.5 else { return }
        }
        fans[index].startDelay = 0
        // Roughly the lag seen on the reference Mac: about 3,300 RPM in 4 to 5 seconds.
        let change = (target - fans[index].speed) * min(1, seconds / 1.2)
        fans[index].speed = max(0, fans[index].speed + min(max(change, -900 * seconds), 2200 * seconds))
        if target == 0, fans[index].speed < 60 { fans[index].speed = 0 }
        if fans[index].speed > 0 { fans[index].speed += thermal.noise(6) }
    }

    /// A quiet, late curve: stopped when cool, 28 % of maximum when warm, faster only when hot.
    private func automaticTarget(for fan: SimulatedMac.Fan) -> Double {
        let temperature = max(thermal.pinned?.cpu ?? thermal.cpu, thermal.pinned?.gpu ?? thermal.gpu)
        let isStopped = fan.target == 0
        if temperature < (isStopped ? 56 : 48) { return 0 }
        let fraction = 0.285 + max(0, temperature - 88) * 0.02
        return fan.limits.clamp(fan.limits.maximum * min(fraction, 1)).rounded()
    }

    mutating func refreshReadings() {
        for (group, hottest) in [
            (SensorGroup.cpu, thermal.pinned?.cpu ?? thermal.cpu),
            (SensorGroup.gpu, thermal.pinned?.gpu ?? thermal.gpu),
        ] {
            let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.filter { $0.group == group }
            for (index, sensor) in sensors.enumerated() {
                // Pinned readings get just enough noise to look alive.
                let noise = thermal.noise(thermal.pinned == nil ? 0.5 : 0.05)
                readings[sensor.key] = Float(hottest - Double(index) * 0.9 + noise)
            }
        }
    }
}
