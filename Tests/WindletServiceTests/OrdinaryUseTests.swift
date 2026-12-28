import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

@Suite struct OrdinaryUseTests {
    /// Scenario: cold start at 40 °C with stopped fans.
    @Test func coldStartLeavesStoppedFansAlone() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 40, gpu: 38)
        await session.run(for: .seconds(3600))

        #expect(session.mac.writes.isEmpty)
        #expect(session.mac.speeds == [0, 0])
        #expect(await session.report.phase == .waiting)
        #expect(await session.report.authority == .macOS)
        #expect(await session.report.session?.effectiveTarget == nil, "no target applies while macOS has the fans")
    }

    @Test func launchStatusAndMonitoringNeverWrite() async {
        let session = SimulatedSession()
        await session.start()
        session.mac.setTemperatures(cpu: 99, gpu: 97)
        await session.run(for: .seconds(600))
        await session.send(.status)
        await session.send(.status, from: Peer(role: .commandLine, user: SimulatedMac.user))
        await session.send(.release(quitting: false))
        await session.run(for: .seconds(10))

        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.phase == .system)
    }

    @Test func returnsToSystemAfterCooldownWithoutFlapping() async throws {
        let session = SimulatedSession(seed: 7)
        await session.start()
        try await session.begin(.target(70))
        session.mac.setLoad(cpuWatts: 8, gpuWatts: 45, burstWatts: 6)
        await session.run(for: .seconds(1200))
        #expect(await session.report.phase == .active)

        session.mac.setLoad(cpuWatts: 3, gpuWatts: 1, burstWatts: 4)
        let cooldown = await session.secondsUntilSystem(limit: 600)
        #expect(try #require(cooldown) < 300)
        let writes = session.mac.writes.count
        await session.run(for: .seconds(3600))

        #expect(session.mac.writes.count == writes, "nothing is written once macOS has the fans")
        #expect(await session.takeoverCount == 1)
        #expect(await session.releaseReasons == [.cooledDown])
        #expect(await session.report.phase == .waiting, "the session stays armed")
        #expect(await session.report.lastRelease?.isConfirmed == true)
        #expect(session.mac.speeds == [0, 0], "macOS may stop the fans again")
    }

    @Test func waitsForSustainedHeat() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        for _ in 0..<20 {
            session.mac.setTemperatures(cpu: 80, gpu: 60)
            await session.run(for: .seconds(12))
            session.mac.setTemperatures(cpu: 55, gpu: 50)
            await session.run(for: .seconds(20))
        }
        #expect(session.mac.writes.isEmpty, "short bursts are macOS's business")
    }

    @Test func takingOverNeverLowersTheExistingCooling() async throws {
        let session = SimulatedSession()
        await session.start()
        // Hot enough for the simulated macOS curve to be well above minimum already.
        session.mac.setTemperatures(cpu: 100, gpu: 90)
        await session.run(for: .seconds(60))
        let before = session.mac.speeds
        #expect(before[0] > 2500)
        session.mac.setTemperatures(cpu: 80, gpu: 70)
        try await session.begin(.target(70, style: .quiet))
        // Freeze macOS's choice by taking over while its fans are still fast.
        await session.run(for: .seconds(40)) { $0.authority == .windlet }
        let first = try #require(session.mac.targetWrites(fan: 0).first)
        #expect(first >= session.mac.speeds[0] - 100)
    }

    @Test func batteryPausesAdaptiveUnlessAllowed() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.setConditions { $0.power = .battery }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(await session.releaseReasons == [.onBattery])
        let writes = session.mac.writes.count
        await session.run(for: .seconds(300))
        #expect(session.mac.writes.count == writes)
        #expect(await session.report.phase == .waiting)

        session.mac.setConditions { $0.power = .adapter }
        #expect(await session.run(for: .seconds(60)) { $0.authority == .windlet }, "resumes on the adapter after a fresh wait")

        let allowed = SimulatedSession()
        await allowed.start()
        allowed.mac.setConditions { $0.power = .battery }
        try await allowed.begin(.target(70, runsOnBattery: true))
        allowed.mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await allowed.run(for: .seconds(60)) { $0.authority == .windlet })
        #expect(await allowed.report.session?.configuredTarget == 70, "no hidden battery offset")
    }

    @Test func quietModeStaysBelowItsCeilingUntilProtectionIsNeeded() async throws {
        let session = try await SimulatedSession.inControl(cpu: 80, style: .quiet)
        await session.run(for: .seconds(600))
        let limits = FanLimits(minimum: 1499, maximum: 5348)!
        #expect(session.mac.targetWrites(fan: 0).allSatisfy { $0 <= limits.rpm(forDemand: 0.6) + 1 })
        #expect(await session.report.message.code == "at-maximum")

        session.mac.setTemperatures(cpu: 96, gpu: 60)
        await session.run(for: .seconds(2))
        #expect(session.mac.targets == [5348, 5776])
    }

    @Test func targetsStayInsideEachFansOwnRange() async throws {
        let session = SimulatedSession(seed: 3)
        await session.start()
        try await session.begin(.target(60))
        for watts in [40.0, 70, 5, 60, 2] {
            session.mac.setLoad(cpuWatts: watts / 3, gpuWatts: watts, burstWatts: 10)
            await session.run(for: .seconds(300))
        }
        #expect(!session.mac.targetWrites().isEmpty)
        #expect(session.mac.targetWrites(fan: 0).allSatisfy { (1499...5348).contains($0) })
        #expect(session.mac.targetWrites(fan: 1).allSatisfy { (1499...5776).contains($0) })
    }

    @Test func monitoringWithoutAWriterCannotStartASession() async {
        let mac = SimulatedMac()
        let service = mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await service.start()
        await service.tick()
        let app = Peer(role: .app, user: SimulatedMac.user)
        let reply = await service.handle(ServiceRequest(.begin(BeginSession(policy: .standard, epoch: nil))), from: app)
        guard case .rejected(.controlUnavailable(let blockers)) = reply else {
            Issue.record("expected a refusal, got \(reply)")
            return
        }
        #expect(blockers.map(\.code) == ["development-build"])
        #expect(service.board.report().authority == .macOS)
        #expect(mac.writes.isEmpty)
    }
}
