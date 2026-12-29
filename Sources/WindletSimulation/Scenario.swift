import WindletCore
import WindletService

/// A named, repeatable run of the production service on a simulated Mac.
public struct Scenario: Sendable {
    public let name: String
    public let summary: String
    private let script: @Sendable (SimulatedSession) async throws -> Void

    public static func named(_ name: String) -> Scenario? {
        all.first { $0.name == name }
    }

    public func run(seed: UInt64) async -> SimulationRecord {
        let session = SimulatedSession(seed: seed)
        await session.start()
        do {
            try await script(session)
        } catch {
            preconditionFailure("The scenario \(name) asked for something the service refuses: \(error)")
        }
        return await SimulationRecord(scenario: self, seed: seed, session: session)
    }

    public static let all: [Scenario] = [
        Scenario(name: "inference", summary: "15 minutes of GPU-heavy work, then idle") { session in
            try await session.begin(policy(70))
            await session.work(for: 60, cpu: 4, gpu: 2)
            await session.work(for: 900, cpu: 8, gpu: 38, burst: 4)
            await session.work(for: 420, cpu: 3, gpu: 1)
        },
        Scenario(name: "builds", summary: "Repeated bursts of CPU work with pauses") { session in
            try await session.begin(policy(75))
            for _ in 0..<3 {
                await session.work(for: 300, cpu: 42, gpu: 4, burst: 12)
                await session.work(for: 240, cpu: 4, gpu: 2, burst: 4)
            }
            await session.work(for: 300, cpu: 3, gpu: 1)
        },
        Scenario(name: "idle", summary: "An hour of light use, during which nothing should happen") { session in
            try await session.begin(policy(75))
            await session.work(for: 3600, cpu: 3, gpu: 1, burst: 6)
        },
        Scenario(name: "pressure", summary: "macOS reports serious thermal pressure") { session in
            try await session.reachControl(cpu: 74, gpu: 60)
            session.mac.setConditions { $0.pressure = .serious }
            await session.run(for: .seconds(20))
            session.mac.setConditions { $0.pressure = .nominal }
            await session.coolDown()
        },
        Scenario(name: "lost-sensors", summary: "All CPU sensors disappear while the CPU is at 95 °C") { session in
            try await session.reachControl(cpu: 95, gpu: 32)
            let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.filter { $0.group == .cpu }.map(\.key)
            session.mac.configure { $0.missingSensors = Set(sensors) }
            await session.run(for: .seconds(20))
        },
        Scenario(name: "stopped-fan", summary: "Fan 2 accepts its target but does not turn") { session in
            session.mac.configure { $0.stuckSpeed = [1: 0] }
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.run(for: .seconds(30))
        },
        Scenario(name: "ignored-target", summary: "Fan 1 accepts a new target but keeps the old one") { session in
            session.mac.configure { $0.discardsTargetOf = [0] }
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.run(for: .seconds(20))
        },
        Scenario(name: "partial-takeover", summary: "Fan 2 refuses to be taken over") { session in
            session.mac.configure { $0.refusesControlOf = [1] }
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.run(for: .seconds(20))
        },
        Scenario(name: "reclaimed", summary: "The firmware takes fan 1 back during a session") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            session.mac.reclaimFan(0)
            await session.run(for: .seconds(20))
        },
        Scenario(name: "failed-return", summary: "Fan 2 refuses to go back until someone tries again") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            session.mac.configure { $0.refusesReturnOf = [1] }
            await session.send(.release(quitting: false))
            await session.run(for: .seconds(25))
            session.mac.configure { $0.refusesReturnOf = [] }
            await session.send(.release(quitting: false))
            await session.run(for: .seconds(5))
        },
        Scenario(name: "app-crash", summary: "The app disappears without saying goodbye") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.crashApp()
            await session.run(for: .seconds(10))
        },
        Scenario(name: "service-crash", summary: "The fan service is killed and started again") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.restartService()
            await session.run(for: .seconds(10))
        },
        Scenario(name: "sleep", summary: "The Mac sleeps for an hour in the middle of a session") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            await session.sleep(for: .seconds(3600))
            session.mac.setTemperatures(cpu: 45, gpu: 42)
            await session.run(for: .seconds(30))
        },
        Scenario(name: "battery", summary: "The power adapter is unplugged during a session") { session in
            try await session.reachControl(cpu: 80, gpu: 60)
            session.mac.setConditions { $0.power = .battery }
            await session.run(for: .seconds(20))
        },
    ]

    private static func policy(_ target: Double) -> AdaptivePolicy {
        // The values above are constants inside the allowed range.
        (try? AdaptivePolicy(targetCelsius: target)) ?? .standard
    }
}

extension SimulatedSession {
    fileprivate func work(for seconds: Double, cpu: Double, gpu: Double, burst: Double = 0) async {
        mac.setLoad(cpuWatts: cpu, gpuWatts: gpu, burstWatts: burst)
        await run(for: .seconds(seconds))
    }

    /// Holds the temperatures steady until Windlet has taken over, or has tried to.
    fileprivate func reachControl(cpu: Double, gpu: Double) async throws {
        try await begin((try? AdaptivePolicy(targetCelsius: 70)) ?? .standard)
        mac.setTemperatures(cpu: cpu, gpu: gpu)
        await run(for: .seconds(60)) { $0.authority == .windlet || $0.lastRelease != nil }
        await run(for: .seconds(12)) { $0.lastRelease != nil }
    }

    fileprivate func coolDown() async {
        mac.setTemperatures(cpu: 48, gpu: 42)
        await run(for: .seconds(300)) { $0.authority == .macOS }
    }
}

/// Everything about one simulated run, in a form that can be printed or saved.
public struct SimulationRecord: Codable, Sendable {
    public struct Sample: Codable, Hashable, Sendable {
        public var seconds: Double
        public var phase: StatusReport.Phase
        public var authority: StatusReport.Authority
        public var reason: StatusReport.Message
        public var hottest: GroupReading?
        public var fanRPM: [Double]
        /// The last target each fan has accepted from Windlet, in the order of `fanRPM`, and nil for one
        /// that has not accepted any yet. Empty while Windlet does not have the fans.
        public var commandedRPM: [Double?]
        /// How many of `events` had happened by then.
        public var eventCount: Int
    }

    public struct Event: Codable, Hashable, Sendable {
        public var seconds: Double
        public var text: String
    }

    public var notice = "Synthetic data. It shows how Windlet decides, not how a real Mac cools or sounds."
    public var scenario: String
    public var summary: String
    public var seed: UInt64
    public var samples: [Sample]
    public var events: [Event]
    public var metrics: SimulationMetrics
    public var final: StatusReport
    /// Taken from the simulated fans themselves, not from what the service reports.
    public var macOSHasFans: Bool

    init(scenario: Scenario, seed: UInt64, session: SimulatedSession) async {
        self.scenario = scenario.name
        summary = scenario.summary
        self.seed = seed
        samples = await session.timeline.map { moment in
            let commanded = moment.report.fans.map(\.commandedRPM)
            return Sample(
                seconds: moment.at.inSeconds,
                phase: moment.report.phase,
                authority: moment.report.authority,
                reason: moment.report.message,
                hottest: moment.report.hottest,
                fanRPM: moment.report.fans.map(\.actualRPM),
                commandedRPM: moment.report.authority == .windlet ? commanded : [],
                eventCount: moment.eventCount
            )
        }
        events = await session.events.map { Event(seconds: $0.at.inSeconds, text: $0.event.summary) }
        metrics = await SimulationMetrics(session)
        final = await session.report
        macOSHasFans = session.mac.macOSHasFans
    }
}
