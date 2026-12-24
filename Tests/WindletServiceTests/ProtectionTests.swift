import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Scenario: extreme load or critical thermal pressure. Protection acts on the very next decision,
/// whatever the ramp, the deadband or the quiet setting would prefer.
@Suite struct ProtectionTests {
    @Test(arguments: ResponseStyle.allCases, [ThermalPressure.serious, .critical])
    func pressureGoesStraightToMaximum(style: ResponseStyle, pressure: ThermalPressure) async throws {
        let session = try await SimulatedSession.inControl(cpu: 73.5, style: style)
        #expect(session.mac.targets[0] < 4000)
        session.mac.setConditions { $0.pressure = pressure }
        await session.service.tick()
        #expect(session.mac.targets == [5348, 5776])
        #expect(await session.report.phase == .protecting)
        #expect(await session.report.session?.effectiveTarget == nil)
    }

    @Test(arguments: ResponseStyle.allCases)
    func extremeTemperatureGoesStraightToMaximum(style: ResponseStyle) async throws {
        let session = try await SimulatedSession.inControl(cpu: 73.5, style: style)
        session.mac.setTemperatures(cpu: 60, gpu: 96)
        await session.run(for: .seconds(2))
        #expect(session.mac.targets == [5348, 5776])
        #expect(await session.report.message.code == "maximum-cooling")
    }

    @Test func aHighTargetDoesNotRaiseTheProtectiveLimitBeyondTheModels() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(85))
        session.mac.setTemperatures(cpu: 96, gpu: 60)
        await session.run(for: .seconds(8))
        #expect(session.mac.targets == [5348, 5776], "95 °C applies even though 85 + 15 is 100")
    }

    @Test func protectionReachesMaximumEvenFromJustBelowIt() async throws {
        let session = try await SimulatedSession.inControl(cpu: 80)
        // Far enough up that the last step is smaller than the ordinary deadband.
        await session.run(for: .seconds(180)) { ($0.fans.first?.commandedRPM ?? 0) > 5000 }
        session.mac.setConditions { $0.pressure = .critical }
        await session.service.tick()
        #expect(session.mac.targets == [5348, 5776])
    }

    @Test func protectionEndsGraduallyAndOnlyAfterTheCauseIsGone() async throws {
        let session = try await SimulatedSession.inControl(cpu: 73.5)
        session.mac.setTemperatures(cpu: 96, gpu: 60)
        await session.run(for: .seconds(6))
        session.mac.setTemperatures(cpu: 68, gpu: 60)
        await session.run(for: .seconds(8))
        #expect(session.mac.targets == [5348, 5776], "holds for ten seconds")
        await session.run(for: .seconds(60))
        #expect(await session.report.phase == .active)
        let targets = session.mac.targetWrites(fan: 0)
        let steps = zip(targets.dropFirst(), targets).map { $0 - $1 }
        #expect(steps.filter { $0 < 0 }.allSatisfy { $0 > -700 }, "no sudden drop")
        #expect(session.mac.targets[0] < 5348)
    }

    @Test func criticalPressureIsLeftToMacOSIfItAlreadyHasTheFans() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setConditions { $0.pressure = .critical }
        session.mac.setTemperatures(cpu: 98, gpu: 98)
        await session.run(for: .seconds(300))
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.message.code == "critical-pressure")
    }

    @Test func seriousPressureShortensTheWait() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        await session.run(for: .seconds(10))
        session.mac.setTemperatures(cpu: 80, gpu: 70)
        session.mac.setConditions { $0.pressure = .serious }
        #expect(await session.run(for: .seconds(7)) { $0.authority == .windlet })
        #expect(session.mac.targets == [5348, 5776])
    }

    @Test func lostReadingsEndControlEvenUnderPressure() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.setConditions { $0.pressure = .critical }
        session.mac.configure { $0.missingSensors = Set(ModelProfile.macBookPro16M1Max.requiredSensors.map(\.key)) }
        #expect(try #require(await session.secondsUntilSystem()) <= 4)
    }
}
