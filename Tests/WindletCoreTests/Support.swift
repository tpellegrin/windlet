@testable import WindletCore

extension FanLimits {
    static let first = FanLimits(minimum: 1499, maximum: 5348)!
    static let second = FanLimits(minimum: 1499, maximum: 5776)!
}

extension FanDescriptor {
    static let first = FanDescriptor(id: FanID(0), limits: .first)
    static let second = FanDescriptor(id: FanID(1), limits: .second)
}

extension HardwareInventory {
    static let reference = HardwareInventory(
        fans: [.first, .second],
        sensors: ModelProfile.macBookPro16M1Max.requiredSensors,
        profile: .macBookPro16M1Max
    )
}

/// Feeds samples to an engine the way the service does, one step at a time.
final class EngineHarness {
    var engine = AdaptiveEngine()
    var now = MonotonicInstant.seconds(100)
    var policy = try! AdaptivePolicy(targetCelsius: 70)
    var pressure = ThermalPressure.nominal
    var power = PowerSource.adapter
    var problems: [TelemetryProblem] = []
    /// What both fans do on their own before Windlet takes over.
    var automaticRPM = 1520.0
    var modes = [FanMode.automatic, .automatic]
    /// What the fans do while Windlet has them. Nil while macOS has them.
    private(set) var commanded: [Double]?
    /// What each fan has accepted since the takeover, and which of them still wait for a target.
    private(set) var accepted = [AcceptedTargets(), AcceptedTargets()]
    private(set) var owed: Set<Int> = []
    /// Fans whose targets get lost on the way. The engine decides on them all the same.
    var undelivered: Set<Int> = []
    private(set) var writes = 0

    init(target: Double = 70, style: ResponseStyle = .balanced) {
        policy = try! AdaptivePolicy(targetCelsius: target, style: style)
    }

    /// Advances time, takes one sample and applies the decision like obedient fans would.
    @discardableResult
    func step(_ seconds: Double = 2, cpu: Double, gpu: Double = 40, verdict: FanVerdict = .verified) -> Decision {
        now = now + .seconds(seconds)
        let limits = [FanLimits.first, .second]
        let fans = limits.indices.map { index in
            FanState(
                id: FanID(index),
                limits: limits[index],
                mode: commanded == nil ? modes[index] : .forced,
                actualRPM: commanded?[index] ?? automaticRPM,
                targetRPM: commanded?[index] ?? automaticRPM
            )
        }
        let telemetry = TelemetryAssessment(
            takenAt: now,
            groups: [
                GroupReading(group: .cpu, celsius: cpu, key: "Tp01"),
                GroupReading(group: .gpu, celsius: gpu, key: "Tg05"),
            ],
            fans: fans,
            problems: problems
        )
        let ownership: FanOwnership = commanded == nil ? .system : .windlet(limits.indices.map {
            ControlledFan(
                descriptor: FanDescriptor(id: FanID($0), limits: limits[$0]),
                accepted: accepted[$0],
                isOwedTarget: owed.contains($0),
                verdict: verdict
            )
        })
        let decision = engine.decide(DecisionInput(
            now: now, telemetry: telemetry, ownership: ownership, policy: policy,
            pressure: pressure, power: power, extremeCelsius: 95
        ))
        switch decision.action {
        case .takeOver(let targets):
            commanded = [automaticRPM, automaticRPM]
            accepted = [AcceptedTargets(), AcceptedTargets()]
            owed = [0, 1]
            deliver(targets)
        case .setTargets(let targets):
            writes += 1
            deliver(targets)
        case .release:
            commanded = nil
        case .hold, .leaveWithSystem:
            break
        }
        return decision
    }

    private func deliver(_ targets: [FanTarget]) {
        for target in targets {
            let index = target.fan.id.index
            guard !undelivered.contains(index) else {
                owed.insert(index)
                continue
            }
            commanded?[index] = target.rpm
            accepted[index].add(target.rpm, at: now)
            owed.remove(index)
        }
    }

    /// Repeats until Windlet has the fans. Returns how long that took, or nil if it never happened.
    func secondsUntilTakeover(cpu: Double, limit: Double = 600) -> Double? {
        let start = now
        while now.since(start).inSeconds < limit {
            step(cpu: cpu)
            if commanded != nil { return now.since(start).inSeconds }
        }
        return nil
    }

    func secondsUntilRelease(cpu: Double, limit: Double = 3600) -> Double? {
        let start = now
        while now.since(start).inSeconds < limit {
            step(cpu: cpu)
            if commanded == nil { return now.since(start).inSeconds }
        }
        return nil
    }
}

extension Decision {
    var releaseReason: ReleaseReason? {
        if case .release(let reason) = action { reason } else { nil }
    }
}
