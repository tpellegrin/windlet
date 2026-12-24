import os
import WindletCore
import WindletService

/// A simulated Mac that runs in real time next to the app.
///
/// The clock, the session lease, the control loop and every timeout run at their real pace. Only
/// the physics are faster, so that heating up takes about one minute instead of five.
public final class LiveSimulation: Sendable {
    public enum Load: String, CaseIterable, Sendable {
        case idle, inference, builds

        public var title: String {
            switch self {
            case .idle: "Idle"
            case .inference: "Inference"
            case .builds: "Builds"
            }
        }

        /// Heavy enough for Adaptive to step in after about a minute at the default target.
        func apply(to mac: SimulatedMac) {
            switch self {
            case .idle: mac.setLoad(cpuWatts: 3, gpuWatts: 1, burstWatts: 5)
            case .inference: mac.setLoad(cpuWatts: 10, gpuWatts: 46, burstWatts: 4)
            case .builds: mac.setLoad(cpuWatts: 30, gpuWatts: 4, burstWatts: 24)
            }
        }
    }

    /// Things that can go wrong on a real Mac, on demand.
    public enum Problem: String, CaseIterable, Sendable {
        case lostSensors, stoppedFan, reclaimedFan, refusedReturn, thermalPressure, otherController

        public var title: String {
            switch self {
            case .lostSensors: "Lose the CPU sensors"
            case .stoppedFan: "Block fan 2"
            case .reclaimedFan: "Let the firmware take back fan 1"
            case .refusedReturn: "Keep fan 2 from returning to macOS"
            case .thermalPressure: "Report serious thermal pressure"
            case .otherController: "Let another app take the fans"
            }
        }
    }

    public static let thermalSpeed = 6.0

    public let mac: SimulatedMac
    public let service: ControlService
    private let loop: ServiceLoop
    private let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
    private let currentLoad = OSAllocatedUnfairLock(initialState: Load.idle)

    public init(seed: UInt64 = 1) {
        mac = SimulatedMac(seed: seed, thermalSpeed: Self.thermalSpeed)
        service = mac.makeService()
        loop = ServiceLoop(service: service)
        load = .idle
    }

    deinit { stop() }

    /// The app's connection to the simulated fan service.
    public func makeClient() async -> LocalServiceClient {
        let client = LocalServiceClient(service: service, peer: Peer(role: .app, user: SimulatedMac.user))
        await client.connect()
        return client
    }

    public func start() {
        let mac = mac, loop = loop
        tasks.withLock { tasks in
            guard tasks.isEmpty else { return }
            tasks = [
                Task.detached { await loop.run() },
                Task.detached {
                    let clock = ContinuousClock()
                    var last = clock.now
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        let now = clock.now
                        // When the real Mac slept, the simulated one just carries on afterwards.
                        mac.advance(by: min(last.duration(to: now), .seconds(1)))
                        last = now
                    }
                },
            ]
        }
    }

    public func stop() {
        tasks.withLock { tasks in
            tasks.forEach { $0.cancel() }
            tasks = []
        }
    }

    /// The work the simulated Mac is doing.
    public var load: Load {
        get { currentLoad.withLock { $0 } }
        set {
            currentLoad.withLock { $0 = newValue }
            newValue.apply(to: mac)
        }
    }

    public func cause(_ problem: Problem) {
        switch problem {
        case .lostSensors:
            let sensors = ModelProfile.macBookPro16M1Max.requiredSensors.filter { $0.group == .cpu }.map(\.key)
            mac.configure { $0.missingSensors = Set(sensors) }
        case .stoppedFan: mac.configure { $0.stuckSpeed = [1: 0] }
        case .reclaimedFan: mac.reclaimFan(0)
        case .refusedReturn: mac.configure { $0.refusesReturnOf = [1] }
        case .thermalPressure: mac.setConditions { $0.pressure = .serious }
        case .otherController: mac.takeFansElsewhere(rpm: 3500)
        }
    }

    /// Undoes every problem. Fans held by the pretend other app go back to automatic mode.
    public func repair() {
        mac.configure { $0 = SimulatedMac.Faults() }
        mac.setConditions { $0.pressure = .nominal }
        if service.board.report().authority == .otherController {
            mac.modes.indices.forEach(mac.reclaimFan)
        }
    }
}
