import Foundation
import Security
import Testing
@testable import WindletService
@testable import WindletXPC

/// Real XPC connections within this process, including the system's code signature checks.
enum TestConnection {
    /// Matches this process and nothing else.
    static func ownRequirement() throws -> CodeRequirement {
        var code: SecCode?
        try #require(SecCodeCopySelf([], &code) == errSecSuccess)
        var staticCode: SecStaticCode?
        try #require(SecCodeCopyStaticCode(try #require(code), [], &staticCode) == errSecSuccess)
        var information: CFDictionary?
        try #require(SecCodeCopySigningInformation(try #require(staticCode), [], &information) == errSecSuccess)
        let hash = try #require((information as? [CFString: Any])?[kSecCodeInfoUnique] as? Data)
        return CodeRequirement(uncheckedText: "cdhash H\"\(hash.map { String(format: "%02x", $0) }.joined())\"")
    }

    static let stranger = CodeRequirement(team: "ZZZZZZZZZZ", identifier: "org.example.stranger", isRelease: false)!

    static func open(
        to service: ControlService,
        role: Peer.Role = .app,
        clientMustBe: CodeRequirement? = nil,
        serviceMustBe: CodeRequirement? = nil,
        timeout: Duration = .seconds(10)
    ) throws -> (listener: ServiceListener, client: XPCServiceClient) {
        let own = try ownRequirement()
        let anonymous = NSXPCListener.anonymous()
        let client = try client(of: anonymous, serviceMustBe: serviceMustBe ?? own, timeout: timeout)
        let listener = try #require(ServiceListener(
            listener: anonymous, role: role, requirement: clientMustBe ?? own, service: service
        ))
        listener.activate()
        return (listener, client)
    }

    static func client(
        of listener: NSXPCListener, serviceMustBe requirement: CodeRequirement, timeout: Duration = .seconds(10)
    ) throws -> XPCServiceClient {
        struct Endpoint: @unchecked Sendable { let value: NSXPCListenerEndpoint }
        let endpoint = Endpoint(value: listener.endpoint)
        return try #require(XPCServiceClient(requirement: requirement, timeout: timeout) {
            NSXPCConnection(listenerEndpoint: endpoint.value)
        })
    }
}
