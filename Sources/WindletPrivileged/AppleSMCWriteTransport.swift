import Darwin
import IOKit
import WindletCore
import WindletHardware
import WindletXPC

/// Proof that this process may change fan settings.
///
/// Holding one is the only way to create `AppleSMCWriteTransport`, and `obtain()` is the only way to
/// get one. It takes no arguments on purpose: there is nothing a caller could claim.
struct ControlAuthorization {
    private init() {}

    static func obtain() -> ControlAuthorization? {
        guard case .success(let decision) = LaunchDecision.make(from: .current()), decision.blockers.isEmpty else {
            return nil
        }
        return ControlAuthorization()
    }
}

extension LaunchDecision.Facts {
    static func current() -> LaunchDecision.Facts {
        LaunchDecision.Facts(
            build: .current,
            identity: .current(),
            user: geteuid(),
            host: SystemHost.identity()
        )
    }
}

/// The way to the fans that survives a connection failing, or not being available right at the start.
///
/// Every new connection needs a new authorization. Trying again can therefore never reach further
/// than the first attempt was allowed to.
struct ReopeningWriteTransport: SMCWriteTransport {
    private let connection = ReopeningConnection<AppleSMCWriteTransport> { () throws(HardwareFailure) in
        guard let authorization = ControlAuthorization.obtain() else { throw .transport(kIOReturnNotPermitted) }
        return try AppleSMCWriteTransport(authorization: authorization)
    }

    func checkAccess() throws(HardwareFailure) {
        try connection.use { (_) throws(HardwareFailure) in }
    }

    func submit(_ request: SMCWriteRequest) throws(HardwareFailure) -> [UInt8] {
        try connection.use { (transport) throws(HardwareFailure) in try transport.submit(request) }
    }
}

/// The only code in Windlet that can change real hardware. Linked into windletd and nothing else.
final class AppleSMCWriteTransport: Sendable {
    private let connection: io_connect_t

    init(authorization: ControlAuthorization) throws(HardwareFailure) {
        connection = try openAppleSMC()
    }

    deinit {
        IOServiceClose(connection)
    }

    func submit(_ request: SMCWriteRequest) throws(HardwareFailure) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: SMCMessage.size)
        var outputSize = output.count
        // The pointers are valid only inside this synchronous call and never leave it.
        let result = request.message.bytes.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { buffer in
                IOConnectCallStructMethod(
                    connection, appleSMCSelector,
                    input.baseAddress, input.count,
                    buffer.baseAddress, &outputSize
                )
            }
        }
        guard result == KERN_SUCCESS else { throw .transport(result) }
        guard outputSize == SMCMessage.size else { throw .malformed("\(outputSize) bytes") }
        return output
    }
}
