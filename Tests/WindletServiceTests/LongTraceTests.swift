import Foundation
import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Hours of simulated work. All numbers describe the simulation, not a real Mac.
@Suite struct LongTraceTests {
    struct Phase {
        var minutes: Double
        var cpu: Double
        var gpu: Double
        var burst = 0.0
    }

    private func run(_ phases: [Phase], seed: UInt64, style: ResponseStyle = .balanced) async throws -> SimulatedSession {
        let session = SimulatedSession(seed: seed)
        await session.start()
        try await session.begin(.target(70, style: style))
        for phase in phases {
            session.mac.setLoad(cpuWatts: phase.cpu, gpuWatts: phase.gpu, burstWatts: phase.burst)
            await session.run(for: .seconds(phase.minutes * 60))
        }
        return session
    }

    /// Long inference, then idle. The motivating case.
    @Test(arguments: [1, 2, 3])
    func sustainedInference(seed: UInt64) async throws {
        let session = try await run([
            Phase(minutes: 5, cpu: 4, gpu: 2), Phase(minutes: 90, cpu: 8, gpu: 38, burst: 4), Phase(minutes: 25, cpu: 3, gpu: 1),
        ], seed: seed)
        let metrics = await SimulationMetrics(session)
        #expect(metrics.takeovers == 1)
        #expect(metrics.confirmedReturns == 1)
        #expect(metrics.longestReturnSeconds <= 1)
        #expect(Double(metrics.speedChanges) / (metrics.forcedSeconds / 3600) < 150, "per hour of control")
        #expect(await session.report.phase == .waiting)

        // Once settled, the hottest sensor stays near the target while the load lasts.
        let settled = await session.timeline.filter { (20 * 60..<95 * 60).contains($0.at.inSeconds) }
        let errors = settled.compactMap { $0.report.hottest?.celsius }.map { $0 - 70 }
        #expect(errors.map(abs).max()! < 4)
        #expect(abs(errors.reduce(0, +) / Double(errors.count)) < 1)
    }

    /// Builds, calls and pauses between them.
    @Test(arguments: [4, 5])
    func aMixedWorkday(seed: UInt64) async throws {
        let session = try await run([
            Phase(minutes: 20, cpu: 5, gpu: 2, burst: 8), Phase(minutes: 6, cpu: 38, gpu: 3, burst: 12),
            Phase(minutes: 25, cpu: 5, gpu: 2, burst: 8), Phase(minutes: 45, cpu: 12, gpu: 8, burst: 6),
            Phase(minutes: 30, cpu: 10, gpu: 44, burst: 6), Phase(minutes: 60, cpu: 3, gpu: 1, burst: 4),
        ], seed: seed)
        let metrics = await SimulationMetrics(session)
        #expect(metrics.takeovers <= 3, "one per hot phase, no flapping")
        #expect(metrics.takeovers == metrics.confirmedReturns)
        #expect(metrics.forcedSeconds < metrics.totalSeconds / 2)
        #expect(session.mac.modes == [0, 0])
    }

    @Test func hoursOfIdlingNeverTouchTheFans() async throws {
        let session = try await run([Phase(minutes: 3 * 60, cpu: 2, gpu: 1, burst: 5)], seed: 6)
        #expect(session.mac.writes.isEmpty)
        #expect(session.mac.speeds == [0, 0])
    }

    /// A load that hovers around the starting point is where a naive threshold would flap.
    @Test(arguments: [7, 8])
    func aBorderlineLoadDoesNotFlap(seed: UInt64) async throws {
        var phases: [Phase] = []
        for _ in 0..<6 {
            phases.append(Phase(minutes: 10, cpu: 10, gpu: 26, burst: 6))
            phases.append(Phase(minutes: 10, cpu: 8, gpu: 12, burst: 6))
        }
        let session = try await run(phases, seed: seed)
        let metrics = await SimulationMetrics(session)
        #expect(metrics.takeovers <= 5, "in two hours")
    }

    @Test func quietModeChangesLessAndNeverSkipsProtection() async throws {
        let phases = [Phase(minutes: 40, cpu: 10, gpu: 50, burst: 8), Phase(minutes: 20, cpu: 3, gpu: 1)]
        let balanced = try await run(phases, seed: 9)
        let quiet = try await run(phases, seed: 9, style: .quiet)
        #expect(quiet.mac.targetWrites(fan: 0).max()! <= balanced.mac.targetWrites(fan: 0).max()!)
        #expect(await SimulationMetrics(quiet).confirmedReturns == 1)
    }
}
