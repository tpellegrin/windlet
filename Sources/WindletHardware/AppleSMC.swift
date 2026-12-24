import IOKit
import WindletCore

/// Opens a user client on the AppleSMC service. The caller owns the connection and must close it.
package func openAppleSMC() throws(HardwareFailure) -> io_connect_t {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != IO_OBJECT_NULL else { throw .unavailable }
    defer { IOObjectRelease(service) }

    var connection: io_connect_t = IO_OBJECT_NULL
    let result = IOServiceOpen(service, mach_task_self_, 0, &connection)
    guard result == KERN_SUCCESS else { throw .transport(result) }
    return connection
}

/// The selector of AppleSMC's structure call.
package let appleSMCSelector: UInt32 = 2

/// Reads from the real SMC. Accepts only `SMCReadRequest`, so it has no way to write.
public final class AppleSMCReadTransport: SMCReadTransport {
    private let connection: io_connect_t

    public init() throws(HardwareFailure) {
        connection = try openAppleSMC()
    }

    deinit {
        IOServiceClose(connection)
    }

    public func exchange(_ request: SMCReadRequest) throws(HardwareFailure) -> [UInt8] {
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
