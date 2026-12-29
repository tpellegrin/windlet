import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// What Windlet makes of the mode a fan reports.
///
/// The simulated fans behave like those of the reference Mac: while macOS has them, resting fans
/// report 3 and turning ones 0.
@Suite struct FanModeTests {
    @Test func restingFansBelongToMacOS() async {
        let session = SimulatedSession()
        await session.start()
        await session.run(for: .seconds(10))
        #expect(session.mac.modes == [3, 3])
        let report = await session.report
        #expect(report.authority == .macOS)
        #expect(report.fans.map(\.mode) == ["system", "system"])
        #expect(report.message.text == "macOS controls the fans.")
    }

    /// macOS lets the fans rest as soon as it has them back, so the two looks see different values.
    @Test func aReturnToRestingFansIsConfirmed() async throws {
        let session = try await SimulatedSession.inControl()
        #expect(session.mac.modes == [1, 1])
        session.mac.setTemperatures(cpu: 45, gpu: 44)
        let writes = session.mac.writes.count
        await session.send(.release(quitting: false))
        #expect(session.mac.modes == [0, 0], "back, and not at rest yet")
        #expect(try #require(await session.secondsUntilSystem()) <= 1)
        #expect(session.mac.modes == [3, 3])

        await session.run(for: .seconds(600))
        #expect(session.mac.writes.dropFirst(writes).map(\.kind) == [.returnToAutomatic, .returnToAutomatic])
        #expect(await session.report.phase == .system)
        #expect(session.mac.load() == .none)
    }

    @Test func macOSTakingItsFansBackEndsTheSession() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.setTemperatures(cpu: 45, gpu: 44)
        let writes = session.mac.writes.count
        session.mac.reclaimFan(0)
        session.mac.reclaimFan(1)
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.modes == [3, 3])
        #expect(await session.releaseReasons == [.fan(FanID(0), .controlReclaimed)])

        session.mac.setTemperatures(cpu: 80, gpu: 60)
        await session.run(for: .seconds(600))
        #expect(session.mac.onlyReturnedFans(after: writes), "no second try")
        #expect(await session.takeoverCount == 1)
    }

    /// Newer Macs were seen to answer like this while macOS has the fans.
    @Test func aFirmwareThatRefusesKeepsTheFansWithMacOS() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.configure { $0.refusesControlOf = [0, 1] }
        session.mac.setTemperatures(cpu: 80, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.lastRelease?.isConfirmed == true })
        #expect(session.mac.writes.contains { $0.kind == .takeControl }, "it did try")
        #expect(session.mac.forcedTime == .zero)
        #expect(session.mac.targetWrites().isEmpty)
        #expect(await session.report.lastRelease?.isFault == true)
        #expect(session.mac.load() == .none)

        let writes = session.mac.writes.count
        await session.run(for: .seconds(600))
        #expect(session.mac.writes.count == writes, "it does not keep trying")
    }

    @Test func anUnknownModeIsNamedAndNobodyIsCredited() async {
        let session = SimulatedSession()
        await session.start()
        session.mac.configure { $0.reportedMode = [1: 2] }
        await session.run(for: .seconds(10))
        let report = await session.report
        #expect(report.authority == .unknown)
        #expect(report.fans.map(\.mode) == ["system", "unrecognized"])
        #expect(report.message.text == "Fan 2 reports mode 2, which Windlet does not know.")
    }

    @Test func anUnknownModeConfirmsNoReturn() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure { $0.reportedMode = [1: 2] }
        await session.send(.release(quitting: false))
        #expect(session.mac.macOSHasFans, "true, but the second fan does not say so")
        #expect(await session.run(for: .seconds(15)) { $0.phase == .unconfirmed })
        await session.run(for: .seconds(3600))
        #expect(await session.report.phase == .unconfirmed)
        #expect(session.mac.load() != .none)

        session.mac.configure { $0.reportedMode = [:] }
        #expect(try #require(await session.secondsUntilSystem()) <= 3)
        #expect(session.mac.load() == .none)
    }
}
