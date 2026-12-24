import AppKit
import Foundation
import SwiftUI
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService
@testable import WindletSimulation

/// The production app model on top of the production service on a simulated Mac.
///
/// Simulated time moves only in `run` and while the app waits for something.
@MainActor
final class Rig {
    enum Kind {
        /// The app's simulation: the service is always there.
        case simulation
        /// A development build: no service, only direct readings.
        case monitoringOnly
        /// A signed build: a service, and direct readings while it cannot be reached.
        case signed
    }

    let mac: SimulatedMac
    let service: ControlService
    let wire: Wire
    let setup = FakeSetup()
    let settings: SettingsStore
    private(set) var model: AppModel!

    init(_ kind: Kind = .simulation, settings: SettingsStore = SettingsStore(file: nil), thermalSpeed: Double = 1) {
        let mac = SimulatedMac(seed: 1, thermalSpeed: thermalSpeed)
        self.mac = mac
        self.settings = settings
        service = mac.makeService()
        wire = Wire(LocalServiceClient(service: service, peer: Peer(role: .app, user: SimulatedMac.user)))
        setup.state = kind == .signed ? .enabled : .notOffered
        let blocker = kind == .signed ? ControlBlocker.serviceNotEnabled : .developmentBuild
        let origin = mac.elapsed
        model = AppModel(environment: AppModel.Environment(
            service: kind == .monitoringOnly ? nil : wire,
            monitor: kind == .simulation ? nil : SimulatedMonitor(mac, blocker: blocker),
            setup: setup,
            settings: settings,
            now: { (mac.elapsed - origin).inSeconds },
            pause: { [weak self] in await self?.letTimePass($0) }
        ))
    }

    func start() async {
        await service.start()
        await wire.client.connect()
        await model.refresh()
    }

    /// Lets time pass for the Mac, its service and the app.
    @discardableResult
    func run(for seconds: Double, until condition: (AppModel) -> Bool = { _ in false }) async -> Bool {
        for step in 0..<Int(seconds * 2) {
            await letTimePass(.milliseconds(500))
            if step.isMultiple(of: 2) { await model.refresh() }
            await Task.yield()
            if condition(model) { return true }
        }
        return false
    }

    /// Time passes, but the app does nothing, as if it hung.
    func runWithoutApp(for seconds: Double) async {
        for _ in 0..<Int(seconds * 2) { await letTimePass(.milliseconds(500)) }
    }

    private func letTimePass(_ duration: Duration) async {
        mac.advance(by: duration)
        await service.tick()
    }

    /// Starts Adaptive and waits until Windlet has the fans.
    func takeOver() async {
        mac.setTemperatures(cpu: 97, gpu: 60)
        await model.startAdaptive()
        await run(for: 30) { $0.report.phase == .active || $0.report.phase == .protecting }
        mac.setTemperatures(cpu: 74, gpu: 60)
        await run(for: 20)
    }

    var macOSHasFans: Bool { mac.modes == [0, 0] }
}

/// A connection that can be cut, or slowed down one request at a time.
final class Wire: ServiceClient, @unchecked Sendable {
    let client: LocalServiceClient
    @MainActor var failure: ServiceConnectionFailure?
    /// Runs after the service has handled a request and before the app gets the answer.
    @MainActor var beforeDelivery: (@MainActor (ServiceCommand) async -> Void)?

    init(_ client: LocalServiceClient) { self.client = client }

    func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply {
        if let failure = await failure { throw failure }
        let reply = try await client.send(command)
        await beforeDelivery?(command)
        return reply
    }
}

/// Reads the simulated fans the way the app reads the real ones: without a writer.
struct SimulatedMonitor: Monitoring {
    private let service: ControlService

    init(_ mac: SimulatedMac, blocker: ControlBlocker) {
        service = mac.makeService(blockers: [blocker], canWrite: false)
    }

    func start() {}
    func stop() {}

    func report() -> StatusReport {
        let done = DispatchSemaphore(value: 0)
        Task.detached { [service] in
            await service.start()
            done.signal()
        }
        done.wait()
        var report = service.board.report()
        report.source = .directReadOnly
        return report
    }
}

@MainActor
final class FakeSetup: ServiceSetup {
    var state = ServiceSetupState.notOffered
    private(set) var calls: [String] = []
    var onUnregister: () -> Void = {}
    var error: (any Error)?

    func register() throws {
        calls.append("register")
        if let error { throw error }
        state = .awaitingApproval
    }

    func unregister() async throws {
        calls.append("unregister")
        onUnregister()
        if let error { throw error }
        state = .notRegistered
    }

    func openSystemSettings() { calls.append("open settings") }
}

@MainActor
final class FakeLoginItem: LoginItem {
    var isEnabled: Bool? = false
    func setEnabled(_ isEnabled: Bool) throws { self.isEnabled = isEnabled }
}

/// Draws a view in a window that never appears on screen.
@MainActor
enum Snapshot {
    static func render(_ view: some View, dark: Bool) -> NSBitmapImageRep? {
        _ = NSApplication.shared
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // The window is never active, but the picture should look as if it were.
        let host = NSHostingView(rootView: view
            .environment(\.controlActiveState, .key)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = appearance
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        // Charts and controls finish their layout in the run loop.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        guard let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * 2, pixelsHigh: Int(host.bounds.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        image.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// Saves the picture if `WINDLET_SCREENSHOTS` names a folder.
    static func save(_ image: NSBitmapImageRep, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["WINDLET_SCREENSHOTS"] else { return }
        try image.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "\(name).png"))
    }
}
