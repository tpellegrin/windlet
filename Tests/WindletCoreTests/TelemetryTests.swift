import Testing
@testable import WindletCore

@Suite struct TelemetryTests {
    private let inventory = HardwareInventory.reference

    /// One sample in which every sensor and fan is fine, except for what `change` replaces.
    private func sample(
        at seconds: Double = 100,
        took: Duration = .milliseconds(5),
        fanCount: Int = 2,
        celsius: (SensorDescriptor) -> Result<Double, HardwareFailure> = { .success($0.group == .cpu ? 60 : 50) },
        fan: (FanID) -> FanSample = {
            FanSample(id: $0, mode: .success(.automatic), actualRPM: .success(1520), targetRPM: .success(1522))
        }
    ) -> HardwareSample {
        HardwareSample(
            startedAt: .seconds(seconds),
            finishedAt: .seconds(seconds) + took,
            reportedFanCount: fanCount,
            sensors: inventory.sensors.map { SensorSample(sensor: $0, celsius: celsius($0)) },
            fans: inventory.fans.map { fan($0.id) }
        )
    }

    private func assess(_ sample: HardwareSample) -> TelemetryAssessment {
        var assessor = TelemetryAssessor()
        return assessor.assess(sample, inventory: inventory, now: sample.finishedAt)
    }

    @Test func acceptsACompleteSample() {
        let result = assess(sample())
        #expect(result.isComplete)
        #expect(result.hottest?.group == .cpu)
        #expect(result.hottest?.celsius == 60)
        #expect(result.fans.count == 2)
    }

    @Test(arguments: SensorGroup.allCases)
    func aLostGroupIsNeverReplacedByTheOther(group: SensorGroup) {
        let result = assess(sample { $0.group == group ? .failure(.device(0x84)) : .success(32) })
        #expect(result.problems == [.lostGroup(group)])
        #expect(result.groups.map(\.group) == SensorGroup.allCases.filter { $0 != group })
    }

    @Test func aSingleMissingSensorIsNamed() {
        let result = assess(sample { $0.key == "Tp0H" ? .failure(.unavailable) : .success(50) })
        #expect(result.problems == [.missingSensors(["Tp0H"])])
    }

    @Test func sensorsMissingSinceDiscoveryCount() {
        var partial = inventory
        partial.sensors.removeAll { $0.key == "Tg05" }
        partial.missingSensors = [SensorDescriptor(key: "Tg05", group: .gpu)]
        var assessor = TelemetryAssessor()
        let sample = sample()
        #expect(
            assessor.assess(sample, inventory: partial, now: sample.finishedAt).problems == [.missingSensors(["Tg05"])]
        )
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, -4, 0, 8.5, 10, 120, 130])
    func implausibleValuesAreNotReadings(value: Double) {
        let result = assess(sample { $0.key == "Tg0D" ? .success(value) : .success(50) })
        #expect(result.problems == [.implausible(["Tg0D"])])
        #expect(result.hottest?.celsius == 50)
    }

    @Test func frozenValuesAreNoticedAfterTenSeconds() {
        var assessor = TelemetryAssessor()
        var firstNoticed: Double?
        for second in stride(from: 100.0, through: 130, by: 2) {
            let sample = sample(at: second) { $0.key == "Tp01" ? .success(61) : .success(50 + second / 100) }
            let result = assessor.assess(sample, inventory: inventory, now: sample.finishedAt)
            if result.problems == [.frozen(["Tp01"])] { firstNoticed = firstNoticed ?? second }
        }
        #expect(firstNoticed == 110)
    }

    @Test func repeatedValuesInQuickSuccessionAreNotFrozen() {
        var assessor = TelemetryAssessor()
        for index in 0..<50 {
            let sample = sample(at: 100 + Double(index) * 0.1)
            #expect(assessor.assess(sample, inventory: inventory, now: sample.finishedAt).isComplete)
        }
    }

    @Test func aLateSampleIsDiscardedAsAWhole() {
        let result = assess(sample(took: .milliseconds(1200)))
        #expect(result.problems == [.late])
        #expect(result.groups.isEmpty && result.fans.isEmpty)
    }

    @Test func aChangedFanCountIsAProblem() {
        #expect(assess(sample(fanCount: 1)).problems == [.fanCountChanged(expected: 2, found: 1)])
        #expect(assess(sample(fanCount: 3)).problems == [.fanCountChanged(expected: 2, found: 3)])
    }

    @Test func impossibleFanReadingsAreProblems() {
        for value in [Double.nan, -1, 9000] {
            let result = assess(sample(fan: { id in
                FanSample(
                    id: id,
                    mode: .success(.automatic),
                    actualRPM: .success(id == FanID(1) ? value : 1520),
                    targetRPM: .success(1522)
                )
            }))
            #expect(result.problems == [.fanUnreadable([FanID(1)])])
            #expect(result.fans.map(\.id) == [FanID(0)])
        }
    }

    @Test func aStandingFanIsAValidReading() {
        let result = assess(sample(fan: {
            FanSample(id: $0, mode: .success(.automatic), actualRPM: .success(0), targetRPM: .success(0))
        }))
        #expect(result.isComplete)
    }

    @Test func withoutAProfileNothingIsATemperature() {
        let unknown = HardwareInventory(fans: inventory.fans, sensors: [], profile: nil)
        var assessor = TelemetryAssessor()
        let sample = sample()
        let result = assessor.assess(sample, inventory: unknown, now: sample.finishedAt)
        #expect(result.problems == [.unknownSensors])
        #expect(result.fans.count == 2, "fan speeds can still be shown")
    }
}
