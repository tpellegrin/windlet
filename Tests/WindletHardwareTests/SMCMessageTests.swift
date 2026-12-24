import CReference
import Testing
@testable import WindletCore
@testable import WindletHardware

private func request(_ key: String, _ command: UInt8, size: UInt32 = 0, payload: [UInt8] = []) -> [UInt8] {
    var output = [UInt8](repeating: 0xAA, count: reference_size())
    reference_request(SMCKey(key)!.code, command, size, payload, payload.count, &output)
    return output
}

private func response(_ type: String, size: UInt32, result: UInt8 = 0, payload: [UInt8]) -> [UInt8] {
    var output = [UInt8](repeating: 0xAA, count: reference_size())
    reference_response(size, SMCKey(type)!.code, result, payload, payload.count, &output)
    return output
}

/// The Swift codec against the layout a C compiler produces, and against bytes read from a real Mac.
@Suite struct SMCMessageTests {
    let fan = FanDescriptor(id: FanID(0), limits: FanLimits(minimum: 1499, maximum: 5348)!)

    @Test func layoutMatchesTheCCompiler() {
        #expect(reference_size() == SMCMessage.size)
        #expect(reference_result_offset() == SMCMessage.Offset.result)
    }

    @Test(arguments: ["FNum", "F0Ac", "F1Md", "Tp01", "Tp0b", "Tg0T"])
    func readRequestsMatchTheCCompiler(key: String) {
        let smcKey = SMCKey(key)!
        #expect(SMCReadRequest.info(smcKey).message.bytes == request(key, 9))
        #expect(SMCReadRequest.value(smcKey, type: .float).message.bytes == request(key, 5, size: 4))
        #expect(SMCReadRequest.value(smcKey, type: .byte).message.bytes == request(key, 5, size: 1))
    }

    @Test func writeRequestsMatchTheCCompiler() throws {
        #expect(try SMCWriteRequest.mode(isForced: true, of: FanID(1)).message.bytes == request("F1Md", 6, size: 1, payload: [1]))
        #expect(try SMCWriteRequest.mode(isForced: false, of: FanID(0)).message.bytes == request("F0Md", 6, size: 1, payload: [0]))
        // 3000.0 as an IEEE 754 single is 0x453B8000, least significant byte first.
        #expect(
            try SMCWriteRequest.target(3000, of: fan).message.bytes
                == request("F0Tg", 6, size: 4, payload: [0x00, 0x80, 0x3B, 0x45])
        )
    }

    /// Payloads read from a MacBookPro18,2 running macOS 27.2.
    @Test(arguments: [
        ([0x00, 0x60, 0xBB, 0x44], 1499.0),
        ([0x00, 0x20, 0xA7, 0x45], 5348.0),
        ([0x00, 0x80, 0xB4, 0x45], 5776.0),
        ([0x00, 0x40, 0xBE, 0x44], 1522.0),
    ] as [([UInt8], Double)])
    func decodesValuesCapturedFromTheReferenceMac(payload: [UInt8], expected: Double) throws {
        let message = try SMCMessage(response: response("flt ", size: 4, payload: payload))
        #expect(message.number(as: .float) == expected)
        #expect(message.dataType == SMCValueType.float.code)
        #expect(message.dataSize == 4)
    }

    @Test func rejectsMalformedAndFailedResponses() {
        #expect(throws: HardwareFailure.self) { try SMCMessage(response: []) }
        #expect(throws: HardwareFailure.self) { try SMCMessage(response: [UInt8](repeating: 0, count: 76)) }
        #expect(throws: HardwareFailure.self) { try SMCMessage(response: [UInt8](repeating: 0, count: 81)) }
        // 0x84 is what the reference Mac answers for a key it does not have.
        #expect(throws: HardwareFailure.device(0x84)) {
            try SMCMessage(response: response("flt ", size: 4, result: 0x84, payload: []))
        }
    }

    @Test func refusesTargetsOutsideTheFansOwnRange() {
        for rpm in [0, 1498.9, 5348.1, -1, .nan, .infinity] {
            #expect(throws: HardwareFailure.self) { try SMCWriteRequest.target(rpm, of: fan) }
        }
        #expect(throws: HardwareFailure.self) { try SMCWriteRequest.mode(isForced: true, of: FanID(10)) }
        #expect(throws: HardwareFailure.self) { try SMCWriteRequest.mode(isForced: true, of: FanID(-1)) }
    }

    @Test func keysMustBeFourPrintableCharacters() {
        #expect(SMCKey("F0A") == nil)
        #expect(SMCKey("F0Acx") == nil)
        #expect(SMCKey("F0\u{0}c") == nil)
        #expect(SMCKey("F0é") == nil)
        #expect(SMCKey("F0Ac")?.description == "F0Ac")
    }
}
