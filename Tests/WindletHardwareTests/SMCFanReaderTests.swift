import Testing
import os
@testable import WindletCore
@testable import WindletHardware
@testable import WindletSimulation

/// Lets a test replace individual answers of the simulated SMC, and records every command byte.
private final class Interceptor: SMCReadTransport {
    private let mac = SimulatedMac()
    private let commands = OSAllocatedUnfairLock(initialState: Set<UInt8>())
    private let replace: @Sendable (String, inout [UInt8]) -> Void

    init(_ replace: @escaping @Sendable (String, inout [UInt8]) -> Void = { _, _ in }) {
        self.replace = replace
        mac.advance(by: .seconds(1))
    }

    var clock: any MonotonicClock { mac.clock }
    var seenCommands: Set<UInt8> { commands.withLock { $0 } }

    func exchange(_ request: SMCReadRequest) throws(HardwareFailure) -> [UInt8] {
        let bytes = request.message.bytes
        commands.withLock { _ = $0.insert(bytes[42]) }
        var answer = try mac.exchange(request)
        replace(String(decoding: bytes[0..<4].reversed(), as: UTF8.self), &answer)
        return answer
    }
}

@Suite struct SMCFanReaderTests {
    private func reader(_ transport: Interceptor, model: String = "MacBookPro18,2") -> SMCFanReader {
        SMCFanReader(transport: transport, model: model, clock: transport.clock)
    }

    @Test func discoversFansWithTheirOwnLimits() throws {
        let inventory = try reader(Interceptor()).discover()
        #expect(inventory.fans.map(\.limits.minimum) == [1499, 1499])
        #expect(inventory.fans.map(\.limits.maximum) == [5348, 5776])
        #expect(inventory.sensors.count == 14)
        #expect(inventory.missingSensors.isEmpty)
        #expect(inventory.profile == .macBookPro16M1Max)
    }

    @Test func readingUsesReadCommandsOnly() throws {
        let transport = Interceptor()
        let reader = reader(transport)
        _ = try reader.sample(reader.discover())
        #expect(transport.seenCommands == [5, 9])
    }

    @Test func unknownModelsGetFansButNoTemperatures() throws {
        let inventory = try reader(Interceptor(), model: "Mac99,1").discover()
        #expect(inventory.profile == nil)
        #expect(inventory.sensors.isEmpty)
        #expect(inventory.fans.count == 2)
    }

    @Test func aFanValueOfAnotherTypeIsNotReinterpreted() {
        // "fpe2", the fixed-point type Intel Macs used, with its two bytes.
        let transport = Interceptor { key, answer in
            guard key == "F0Ac" else { return }
            answer.replaceSubrange(32..<36, with: "2epf".utf8)
            answer[28] = 2
        }
        #expect(throws: HardwareFailure.self) { try reader(transport).discover() }
    }

    @Test func aSensorOfAnotherTypeCountsAsMissing() throws {
        let transport = Interceptor { key, answer in
            if key == "Tp05" { answer[28] = 2 }
        }
        let inventory = try reader(transport).discover()
        #expect(inventory.missingSensors.map(\.key) == ["Tp05"])
        #expect(inventory.sensors.count == 13)
    }

    @Test func impossibleLimitsStopDiscovery() {
        let transport = Interceptor { key, answer in
            if key == "F1Mx" { answer.replaceSubrange(48..<52, with: [0, 0, 0, 0]) }
        }
        #expect(throws: HardwareFailure.self) { try reader(transport).discover() }
    }

    @Test func anImplausibleFanCountStopsDiscovery() {
        let transport = Interceptor { key, answer in
            if key == "FNum" { answer[48] = 200 }
        }
        #expect(throws: HardwareFailure.self) { try reader(transport).discover() }
    }

    @Test func oneBadSensorDoesNotHideTheOthers() throws {
        let transport = Interceptor { key, answer in
            // A quiet NaN, as a 32-bit float.
            if key == "Tg0L", answer[42] == 0, answer[28] == 0 { answer.replaceSubrange(48..<52, with: [0, 0, 0xC0, 0x7F]) }
        }
        let reader = reader(transport)
        let sample = try reader.sample(reader.discover())
        let failed = sample.sensors.filter { if case .failure = $0.celsius { true } else { false } }
        #expect(failed.map(\.sensor.key) == ["Tg0L"])
    }

    /// 0 and 3 were seen on the reference Mac while macOS had the fans: 3 with resting fans, 0 with
    /// turning ones. 2 used to mean manual control on some Intel Macs, so it is not guessed either.
    @Test(arguments: [
        (0, FanMode.automatic), (1, .forced), (3, .system),
        (2, .unrecognized(2)), (4, .unrecognized(4)), (255, .unrecognized(255)),
    ] as [(UInt8, FanMode)])
    func onlyKnownModesAreNamed(value: UInt8, mode: FanMode) throws {
        let transport = Interceptor { key, answer in
            if key == "F0Md" { answer[48] = value }
        }
        #expect(try reader(transport).mode(of: FanID(0)) == mode)
        #expect(mode.belongsToMacOS == [0, 3].contains(value))
    }

    @Test func writesReachTheSimulatedFansThroughTheRealCodec() throws {
        let mac = SimulatedMac()
        let writer = SMCFanWriter(transport: mac)
        let fan = FanDescriptor(id: FanID(1), limits: FanLimits(minimum: 1499, maximum: 5776)!)
        try writer.takeControl(of: fan.id)
        try writer.setTarget(3000, of: fan)
        #expect(mac.modes == [3, 1], "the other fan keeps resting")
        #expect(mac.targets[1] == 3000)
        try writer.returnToAutomatic(fan.id)
        #expect(mac.writes.map(\.kind) == [.takeControl, .target(3000), .returnToAutomatic])
        #expect(mac.writes.allSatisfy { $0.fan == 1 })
    }
}

/// Facts about whatever Mac runs the tests. Nothing here touches the SMC.
@Suite struct SystemHostTests {
    @Test func identifiesTheMacAndTheBoot() {
        let identity = SystemHost.identity()
        #expect(!identity.model.isEmpty && identity.model != "unknown")
        #expect(!identity.systemBuild.isEmpty && identity.systemBuild != "unknown")
        #expect(SystemHost.bootSession() != nil)
        #expect(SystemHost.bootSession() == SystemHost.bootSession())
    }

    @Test func theClockMovesForward() {
        let clock = SystemMonotonicClock()
        let first = clock.now()
        // Without a pause both looks can fall into the same tick, which lasts 42 ns.
        usleep(10)
        #expect(clock.now() > first)
    }

    /// The service compares the time of a command with its own. That works only if the clock belongs to
    /// the Mac and not to whoever happens to read it.
    @Test func theClockIsTheSameForEveryone() {
        let early = SystemMonotonicClock()
        usleep(20_000)
        let late = SystemMonotonicClock()
        let first = early.now()
        let second = late.now()
        let third = early.now()
        #expect(first <= second && second <= third)
    }

    @Test func thermalStatesKeepTheirOrder() {
        #expect(SystemHost.thermalPressure(.nominal) == .nominal)
        #expect(SystemHost.thermalPressure(.fair) == .fair)
        #expect(SystemHost.thermalPressure(.serious) == .serious)
        #expect(SystemHost.thermalPressure(.critical) == .critical)
        #expect(ThermalPressure.nominal < .fair && .fair < ThermalPressure.serious && .serious < ThermalPressure.critical)
    }
}
