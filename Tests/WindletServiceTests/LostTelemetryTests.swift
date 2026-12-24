import Testing
@testable import WindletCore
@testable import WindletHardware
@testable import WindletService
@testable import WindletSimulation

/// When the readings cannot be trusted, the only safe conclusion is to let go.
@Suite struct LostTelemetryTests {
    private static func keys(_ group: SensorGroup) -> Set<String> {
        Set(ModelProfile.macBookPro16M1Max.requiredSensors.filter { $0.group == group }.map(\.key))
    }

    /// Scenario: a 95 °C critical reading disappears, leaving only cool readings elsewhere.
    ///
    /// macfan read this as cooling and dropped both requests from 2,749 to 1,499 RPM.
    @Test(arguments: SensorGroup.allCases)
    func losingAHotGroupIsNotCooling(group: SensorGroup) async throws {
        let session = try await SimulatedSession.inControl(
            cpu: group == .cpu ? 95 : 32,
            gpu: group == .gpu ? 95 : 32
        )
        let writes = session.mac.writes.count
        session.mac.configure { $0.missingSensors = Self.keys(group) }

        #expect(try #require(await session.secondsUntilSystem()) <= 4)
        #expect(session.mac.onlyReturnedFans(after: writes), "no lower target was ever written")
        #expect(await session.releaseReasons == [.telemetry(.lostGroup(group))])
        #expect(await session.report.phase == .system, "the session is over")
        #expect(await session.report.groups.count == 1)
        #expect(await session.report.hottest == nil, "32 °C from the other group would look like a cool Mac")
    }

    enum Damage: String, CaseIterable {
        case oneSensorMissing, notANumber, infinite, zero, impossiblyHot, shortAnswer, longAnswer, emptyAnswer, unreachable, fanCount

        func apply(_ faults: inout SimulatedMac.Faults) {
            switch self {
            case .oneSensorMissing: faults.missingSensors = ["Tp0D"]
            case .notANumber: faults.sensorOverrides = ["Tp01": .nan]
            case .infinite: faults.sensorOverrides = ["Tg05": .infinity]
            case .zero: faults.sensorOverrides = ["Tp0b": 0]
            case .impossiblyHot: faults.sensorOverrides = ["Tg0T": 400]
            case .shortAnswer: faults.answerLength = 76
            case .longAnswer: faults.answerLength = 81
            case .emptyAnswer: faults.answerLength = 0
            case .unreachable: faults.isUnreachable = true
            case .fanCount: faults.reportedFanCount = 1
            }
        }
    }

    @Test(arguments: Damage.allCases)
    func refusesToTakeOverOnDamagedReadings(damage: Damage) async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.configure { damage.apply(&$0) }
        session.mac.setTemperatures(cpu: 90, gpu: 88)
        await session.run(for: .seconds(300))
        #expect(session.mac.writes.isEmpty)
        #expect(await session.report.phase != .active)
    }

    @Test(arguments: Damage.allCases)
    func letsGoWhenReadingsStayDamaged(damage: Damage) async throws {
        let session = try await SimulatedSession.inControl()
        let writes = session.mac.writes.count
        session.mac.configure { damage.apply(&$0) }
        await session.run(for: .seconds(4))

        #expect(session.mac.onlyReturnedFans(after: writes), "no stale decision was carried out")
        if damage == .unreachable {
            // Nothing can be written either. The one thing left is not to pretend otherwise.
            await session.run(for: .seconds(20))
            #expect(await session.report.authority == .unconfirmed)
        } else {
            #expect(session.mac.modes == [0, 0], "both fans are back within four seconds")
        }

        // Once the hardware can be read again, the return is confirmed and nothing restarts.
        session.mac.configure { $0 = SimulatedMac.Faults() }
        #expect(await session.secondsUntilSystem() != nil)
        await session.run(for: .seconds(300))
        #expect(await session.takeoverCount == 1)
        #expect(session.mac.onlyReturnedFans(after: writes))
    }

    @Test func toleratesASingleMissedSample() async throws {
        let session = try await SimulatedSession.inControl()
        let before = session.mac.targets
        session.mac.configure { $0.missingSensors = Self.keys(.cpu) }
        await session.run(for: .seconds(0.1))
        #expect(await session.report.message.code == "rechecking-telemetry")
        session.mac.configure { $0.missingSensors = [] }
        await session.run(for: .seconds(30))

        #expect(await session.report.phase == .active)
        #expect(await session.releaseReasons.isEmpty)
        #expect(session.mac.targets[0] >= before[0], "a gap never lowers the fans")
    }

    @Test func detectsFrozenReadings() async throws {
        let session = try await SimulatedSession.inControl()
        session.mac.configure { $0.isFrozen = true }
        #expect(try #require(await session.secondsUntilSystem()) <= 14)
        guard case .telemetry(.frozen) = await session.releaseReasons.first else {
            Issue.record("expected frozen readings to be named as the reason")
            return
        }
    }

    @Test func discardsReadingsThatTookTooLong() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.target(70))
        session.mac.setTemperatures(cpu: 90, gpu: 60)
        session.mac.configure { $0.latency = .milliseconds(80) } // About 1.7 s per sample.
        await session.run(for: .seconds(120))
        #expect(session.mac.writes.isEmpty)
    }

    /// Scenario: old timestamps. The hardware has none, so this is checked where samples are judged.
    @Test func rejectsOldFutureAndRepeatedTimestamps() throws {
        let mac = SimulatedMac()
        let reader = SMCFanReader(transport: mac, model: SimulatedMac.host.model, clock: mac.clock)
        let inventory = try reader.discover()
        let sample = try reader.sample(inventory)
        var assessor = TelemetryAssessor()

        #expect(assessor.assess(sample, inventory: inventory, now: sample.finishedAt + .seconds(4)).problems == [.outdated])
        #expect(assessor.assess(sample, inventory: inventory, now: MonotonicInstant(.zero)).problems == [.outdated])
        #expect(assessor.assess(sample, inventory: inventory, now: sample.finishedAt).isComplete)
        #expect(assessor.assess(sample, inventory: inventory, now: sample.finishedAt).problems == [.outOfOrder])
    }
}
