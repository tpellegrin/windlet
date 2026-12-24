import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import notify
import os

/// Tells the service about sleep, wake, power source and thermal pressure changes as they happen.
///
/// The control loop checks power and pressure every cycle anyway. These events only make it sooner.
/// Sleep is different: macOS waits for an answer, which is when the fans have to be back.
final class PowerEvents: Sendable {
    /// From IOKit/IOMessage.h, whose macros Swift cannot import. Checked against it in the tests.
    enum Message {
        static let canSleep: UInt32 = 0xE000_0270
        static let willSleep: UInt32 = 0xE000_0280
        static let hasPoweredOn: UInt32 = 0xE000_0300
    }

    private struct Registration: @unchecked Sendable {
        var rootPort: io_connect_t = 0
        var port: IONotificationPortRef?
    }

    private let willSleep: @Sendable () async -> Void
    private let didWake: @Sendable () async -> Void
    private let queue = DispatchQueue(label: "windlet.power")
    private let registration = OSAllocatedUnfairLock(initialState: Registration())

    /// - Parameters:
    ///   - willSleep: macOS stays awake until this returns, for up to 30 seconds.
    ///   - didChange: called for changes of power source and thermal pressure.
    init(
        willSleep: @escaping @Sendable () async -> Void,
        didWake: @escaping @Sendable () async -> Void,
        didChange: @escaping @Sendable () -> Void
    ) {
        self.willSleep = willSleep
        self.didWake = didWake
        observeSleep()

        var token: Int32 = 0
        notify_register_dispatch(kIOPSNotifyPowerSource, &token, queue) { _ in didChange() }
        // The notification is only sent to processes that have asked for the state once.
        _ = ProcessInfo.processInfo.thermalState
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { _ in didChange() }
    }

    /// Lives as long as the process, so nothing is ever unregistered.
    private func observeSleep() {
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let context = Unmanaged.passRetained(self).toOpaque()
        let rootPort = IORegisterForSystemPower(context, &port, { context, _, message, argument in
            guard let context else { return }
            let events = Unmanaged<PowerEvents>.fromOpaque(context).takeUnretainedValue()
            events.receive(message, identifier: Int(bitPattern: argument))
        }, &notifier)
        guard rootPort != 0, let port else { return }
        let registered = Registration(rootPort: rootPort, port: port)
        registration.withLock { $0 = registered }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    private func receive(_ message: UInt32, identifier: Int) {
        switch message {
        case Message.canSleep:
            allowSleep(identifier)
        case Message.willSleep:
            Task {
                await willSleep()
                allowSleep(identifier)
            }
        case Message.hasPoweredOn:
            Task { await didWake() }
        default:
            break
        }
    }

    private func allowSleep(_ identifier: Int) {
        IOAllowPowerChange(registration.withLock { $0.rootPort }, identifier)
    }
}
