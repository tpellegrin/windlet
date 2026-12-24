import WindletCore

/// Four printable ASCII characters naming a value inside the SMC.
public struct SMCKey: Hashable, Sendable, CustomStringConvertible {
    public let code: UInt32

    public init(code: UInt32) {
        self.code = code
    }

    /// Returns nil unless `name` is exactly four printable ASCII characters.
    public init?(_ name: String) {
        let bytes = Array(name.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        code = bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }

    public var description: String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }
        return String(decoding: bytes.map { (0x20...0x7E).contains($0) ? $0 : 0x3F }, as: UTF8.self)
    }

    static let fanCount = SMCKey(code: 0x464E_756D) // "FNum"

    static func fan(_ fan: FanID, _ field: FanField) throws(HardwareFailure) -> SMCKey {
        guard (0...9).contains(fan.index), let key = SMCKey("F\(fan.index)\(field.rawValue)") else {
            throw .malformed("fan number \(fan.index)")
        }
        return key
    }
}

enum FanField: String {
    case actual = "Ac"
    case minimum = "Mn"
    case maximum = "Mx"
    case target = "Tg"
    case mode = "Md"
}

/// The two value types Windlet accepts. On supported Macs every fan and temperature key uses one
/// of them. Anything else means the hardware is not what Windlet expects, so it is refused rather
/// than reinterpreted.
public enum SMCValueType: Sendable {
    /// 32-bit IEEE float, least significant byte first.
    case float
    case byte

    public var code: UInt32 {
        switch self {
        case .float: 0x666C_7420 // "flt "
        case .byte: 0x7569_3820 // "ui8 "
        }
    }

    public var size: Int {
        switch self {
        case .float: 4
        case .byte: 1
        }
    }
}

/// One AppleSMC request or response: exactly 80 bytes.
///
/// The bytes are placed by hand. A Swift struct or tuple that mirrors the C declaration does not
/// work: Swift lets the next field move into the padding after `keyInfo`, which shifts every field
/// behind it. Offsets are checked against a C compiler in WindletHardwareTests.
public struct SMCMessage: Hashable, Sendable {
    public static let size = 80
    static let payloadCapacity = 32

    enum Offset {
        static let key = 0
        static let dataSize = 28
        static let dataType = 32
        static let result = 40
        static let command = 42
        static let payload = 48
    }

    enum Command: UInt8 {
        case readValue = 5
        case writeValue = 6
        case readKeyInfo = 9
    }

    public private(set) var bytes: [UInt8]

    init(key: SMCKey, command: Command, dataSize: Int = 0, payload: [UInt8] = []) {
        precondition(payload.count <= Self.payloadCapacity)
        bytes = [UInt8](repeating: 0, count: Self.size)
        setWord(key.code, at: Offset.key)
        setWord(UInt32(dataSize), at: Offset.dataSize)
        bytes[Offset.command] = command.rawValue
        for (index, byte) in payload.enumerated() {
            bytes[Offset.payload + index] = byte
        }
    }

    /// Accepts a response only if it has the right length and the SMC reports success.
    public init(response: [UInt8]) throws(HardwareFailure) {
        guard response.count == Self.size else { throw .malformed("\(response.count) bytes instead of \(Self.size)") }
        guard response[Offset.result] == 0 else { throw .device(response[Offset.result]) }
        bytes = response
    }

    var dataSize: Int { Int(word(at: Offset.dataSize)) }
    var dataType: UInt32 { word(at: Offset.dataType) }

    func number(as type: SMCValueType) -> Double {
        switch type {
        case .float: Double(Float(bitPattern: word(at: Offset.payload)))
        case .byte: Double(bytes[Offset.payload])
        }
    }

    /// Structure fields are in host order, which is little-endian on every Apple silicon Mac.
    private func word(at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }

    private mutating func setWord(_ value: UInt32, at offset: Int) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(index)))
        }
    }
}

/// The only requests an unprivileged process can form. Neither can change anything.
public struct SMCReadRequest: Hashable, Sendable {
    public let message: SMCMessage

    static func info(_ key: SMCKey) -> SMCReadRequest {
        SMCReadRequest(message: SMCMessage(key: key, command: .readKeyInfo))
    }

    static func value(_ key: SMCKey, type: SMCValueType) -> SMCReadRequest {
        SMCReadRequest(message: SMCMessage(key: key, command: .readValue, dataSize: type.size))
    }
}

/// The only writes that exist: a fan's mode and a fan's target. No other key can be expressed.
public struct SMCWriteRequest: Hashable, Sendable {
    public let message: SMCMessage

    static func mode(isForced: Bool, of fan: FanID) throws(HardwareFailure) -> SMCWriteRequest {
        let key = try SMCKey.fan(fan, .mode)
        return SMCWriteRequest(message: SMCMessage(
            key: key,
            command: .writeValue,
            dataSize: SMCValueType.byte.size,
            payload: [isForced ? 1 : 0]
        ))
    }

    /// Refuses a target outside the fan's own range instead of quietly adjusting it.
    static func target(_ rpm: Double, of fan: FanDescriptor) throws(HardwareFailure) -> SMCWriteRequest {
        guard rpm.isFinite, rpm >= fan.limits.minimum, rpm <= fan.limits.maximum else {
            throw .malformed("target outside the range of \(fan.id)")
        }
        let key = try SMCKey.fan(fan.id, .target)
        let pattern = Float(rpm).bitPattern
        let payload = (0..<4).map { UInt8(truncatingIfNeeded: pattern >> (8 * UInt32($0))) }
        return SMCWriteRequest(message: SMCMessage(
            key: key,
            command: .writeValue,
            dataSize: SMCValueType.float.size,
            payload: payload
        ))
    }
}
