import os
import WindletCore

/// Carries one read request to an SMC, real or simulated, and returns the raw answer.
public protocol SMCReadTransport: Sendable {
    func exchange(_ request: SMCReadRequest) throws(HardwareFailure) -> [UInt8]
}

/// Carries one write request. Only windletd links an implementation that reaches real hardware.
public protocol SMCWriteTransport: Sendable {
    /// Succeeds if a request could be submitted right now. Submits nothing.
    func checkAccess() throws(HardwareFailure)
    func submit(_ request: SMCWriteRequest) throws(HardwareFailure) -> [UInt8]
}

/// Opens a connection when it is needed, and opens a new one after the old one failed.
///
/// A connection that cannot be opened right after the start may work a moment later. This makes one
/// attempt per use and never waits, so whoever uses it decides how often to try.
public final class ReopeningConnection<Transport: Sendable>: Sendable {
    private let open: @Sendable () throws(HardwareFailure) -> Transport
    private let current = OSAllocatedUnfairLock<Transport?>(initialState: nil)

    public init(open: @escaping @Sendable () throws(HardwareFailure) -> Transport) {
        self.open = open
    }

    public func use<Answer>(
        _ body: (Transport) throws(HardwareFailure) -> Answer
    ) throws(HardwareFailure) -> Answer {
        let transport: Transport
        if let existing = current.withLock({ $0 }) {
            transport = existing
        } else {
            let opened = try open()
            current.withLock { $0 = opened }
            transport = opened
        }
        do {
            return try body(transport)
        } catch {
            // The SMC answering with an error is an answer. IOKit refusing the call may mean that the
            // connection is gone.
            if case .transport = error { current.withLock { $0 = nil } }
            throw error
        }
    }
}

/// The read-only connection to this Mac's SMC. Missing hardware is an error of each request rather
/// than of the whole process, for example in a virtual machine.
public struct ReopeningReadTransport: SMCReadTransport {
    private let connection: ReopeningConnection<any SMCReadTransport>

    public init(
        open: @escaping @Sendable () throws(HardwareFailure) -> any SMCReadTransport = {
            () throws(HardwareFailure) in try AppleSMCReadTransport()
        }
    ) {
        connection = ReopeningConnection(open: open)
    }

    public func exchange(_ request: SMCReadRequest) throws(HardwareFailure) -> [UInt8] {
        try connection.use { (transport) throws(HardwareFailure) in try transport.exchange(request) }
    }
}

/// Discovers and reads fans and sensors through an SMC transport.
public struct SMCFanReader: FanHardwareReading {
    private let transport: any SMCReadTransport
    private let model: String
    private let clock: any MonotonicClock

    public init(transport: any SMCReadTransport, model: String, clock: any MonotonicClock) {
        self.transport = transport
        self.model = model
        self.clock = clock
    }

    public func discover() throws(HardwareFailure) -> HardwareInventory {
        try requireType(.byte, of: .fanCount)
        let count = Int(try number(.fanCount, as: .byte))
        guard count <= 10 else { throw .malformed("\(count) fans") }

        var fans: [FanDescriptor] = []
        for index in 0..<count {
            let id = FanID(index)
            for field in [FanField.actual, .minimum, .maximum, .target] {
                try requireType(.float, of: .fan(id, field))
            }
            try requireType(.byte, of: .fan(id, .mode))
            let minimum = try number(.fan(id, .minimum), as: .float)
            let maximum = try number(.fan(id, .maximum), as: .float)
            guard let limits = FanLimits(minimum: minimum, maximum: maximum) else {
                throw .malformed("impossible speed range for \(id)")
            }
            fans.append(FanDescriptor(id: id, limits: limits))
        }

        let profile = ModelProfile.known(for: model)
        var sensors: [SensorDescriptor] = []
        var missing: [SensorDescriptor] = []
        for sensor in profile?.requiredSensors ?? [] {
            if let key = SMCKey(sensor.key), (try? requireType(.float, of: key)) != nil {
                sensors.append(sensor)
            } else {
                missing.append(sensor)
            }
        }
        return HardwareInventory(fans: fans, sensors: sensors, missingSensors: missing, profile: profile)
    }

    public func sample(
        _ inventory: HardwareInventory, while shouldContinue: () -> Bool
    ) throws(HardwareFailure) -> HardwareSample {
        let startedAt = clock.now()
        let count = Int(try number(.fanCount, as: .byte))
        var isCut = false
        func next<Value>(_ read: () throws(HardwareFailure) -> Value) -> Result<Value, HardwareFailure> {
            isCut = isCut || !shouldContinue()
            guard !isCut else { return .failure(.unavailable) }
            return attempt(read)
        }
        let sensors = inventory.sensors.map { sensor in
            SensorSample(sensor: sensor, celsius: next { () throws(HardwareFailure) -> Double in
                guard let key = SMCKey(sensor.key) else { throw .unavailable }
                return try number(key, as: .float)
            })
        }
        let fans = inventory.fans.map { fan in
            FanSample(
                id: fan.id,
                mode: next { () throws(HardwareFailure) -> FanMode in try mode(of: fan.id) },
                actualRPM: next { () throws(HardwareFailure) -> Double in
                    try number(.fan(fan.id, .actual), as: .float)
                },
                targetRPM: next { () throws(HardwareFailure) -> Double in try target(of: fan.id) }
            )
        }
        return HardwareSample(
            startedAt: startedAt,
            finishedAt: clock.now(),
            reportedFanCount: count,
            sensors: sensors,
            fans: fans
        )
    }

    public func mode(of fan: FanID) throws(HardwareFailure) -> FanMode {
        switch try number(.fan(fan, .mode), as: .byte) {
        case 0: .automatic
        case 1: .forced
        case 3: .system
        case let value: .unrecognized(UInt64(value))
        }
    }

    public func target(of fan: FanID) throws(HardwareFailure) -> Double {
        try number(.fan(fan, .target), as: .float)
    }

    private func number(_ key: SMCKey, as type: SMCValueType) throws(HardwareFailure) -> Double {
        let value = try SMCMessage(response: transport.exchange(.value(key, type: type))).number(as: type)
        guard value.isFinite else { throw .malformed("\(key) is not a number") }
        return value
    }

    private func requireType(_ type: SMCValueType, of key: SMCKey) throws(HardwareFailure) {
        let info = try SMCMessage(response: transport.exchange(.info(key)))
        guard info.dataType == type.code, info.dataSize == type.size else {
            throw .malformed("\(key) has type \(SMCKey(code: info.dataType)) and size \(info.dataSize)")
        }
    }

    private func attempt<Value>(_ body: () throws(HardwareFailure) -> Value) -> Result<Value, HardwareFailure> {
        do { return .success(try body()) } catch { return .failure(error) }
    }
}

/// Performs the three fan operations through an SMC write transport.
///
/// Success here only means the SMC accepted the message. Whether the fan obeyed is checked by
/// reading it back; see `FanVerifier`.
public struct SMCFanWriter: FanHardwareWriting {
    private let transport: any SMCWriteTransport

    public init(transport: any SMCWriteTransport) {
        self.transport = transport
    }

    public func checkAccess() throws(HardwareFailure) {
        try transport.checkAccess()
    }

    public func takeControl(of fan: FanID) throws(HardwareFailure) {
        try submit(.mode(isForced: true, of: fan))
    }

    public func setTarget(_ rpm: Double, of fan: FanDescriptor) throws(HardwareFailure) {
        try submit(.target(rpm, of: fan))
    }

    public func returnToAutomatic(_ fan: FanID) throws(HardwareFailure) {
        try submit(.mode(isForced: false, of: fan))
    }

    private func submit(_ request: SMCWriteRequest) throws(HardwareFailure) {
        _ = try SMCMessage(response: transport.submit(request))
    }
}
