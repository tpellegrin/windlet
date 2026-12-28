// Shows whom a running fan service answers. For the operator of docs/validation.md.
//
//   swiftc -o probe Scripts/service-probe.swift
//   ./probe com.example.windlet
//
// It sends an empty request to both of the service's connections. An empty request changes nothing: a
// service that lets the probe in answers that it does not understand. A service that recognizes only its
// own app and tool does not answer at all.
import Foundation

@objc protocol ServiceEndpoint {
    func exchange(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

/// What came back within five seconds.
func probe(_ connection: NSXPCConnection) -> String {
    let answers = DispatchQueue(label: "answers")
    let isDone = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var answer = "no answer within 5 seconds"
    @Sendable func finish(_ text: String) {
        answers.sync { answer = text }
        isDone.signal()
    }
    connection.remoteObjectInterface = NSXPCInterface(with: ServiceEndpoint.self)
    connection.activate()
    defer { connection.invalidate() }
    let service = connection.remoteObjectProxyWithErrorHandler { error in
        finish("refused or not there (\((error as NSError).domain) \((error as NSError).code))")
    } as? any ServiceEndpoint
    service?.exchange(Data()) { finish("ANSWERED: \(String(decoding: $0, as: UTF8.self))") }
    _ = isDone.wait(timeout: .now() + 5)
    return answers.sync { answer }
}

if CommandLine.arguments.count == 2 {
    for role in ["app", "cli"] {
        let name = "\(CommandLine.arguments[1]).service.\(role)"
        print("\(name): \(probe(NSXPCConnection(machServiceName: name, options: .privileged)))")
    }
} else {
    print("usage: probe <bundle identifier of the app>")
}
