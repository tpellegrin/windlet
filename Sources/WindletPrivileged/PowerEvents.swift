import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import notify
import os

/// Tells the service about sleep, wake, power source and thermal pressure changes as they happen.
///
/// The control loop checks power and pressure every cycle anyway. These events only make it sooner.
/// Sleep is different: macOS waits for an answer, which is when the fans have to be back. Without
/// that warning nobody would return them, so whoever takes over fans has to ask `warnsBeforeSleep`.
final class PowerEvents: Sendable {
    /// From IOKit/IOMessage.h, whose macros Swift cannot import. Checked against it in the tests.
    enum Message {
        static let canSleep: UInt32 = 0xE000_0270
        /// The Mac stops being fully awake. It may still work in the background, now and later.
        static let willSleep: UInt32 = 0xE000_0280
        /// The Mac is fully awake again. Neither the background work in between nor the sleep after it is
        /// announced. The headers do not say so, but Apple's published kernel does, in IOPMrootDomain.cpp.
        static let hasPoweredOn: UInt32 = 0xE000_0300
    }

    /// Receives a message and the identifier that its answer has to name.
    typealias Receiver = @Sendable (_ message: UInt32, _ identifier: Int) -> Void
    /// Allows the sleep that a message announced.
    typealias Answer = @Sendable (_ identifier: Int) -> Void

    private enum Step {
        /// Without an identifier, nobody waits for an answer.
        case willSleep(identifier: Int?)
        case didWake
    }

    /// False if macOS does not tell this process when the Mac goes to sleep.
    let warnsBeforeSleep: Bool
    /// True if this process was started while a sleeping Mac works in the background, for example after a
    /// crash. The next thing macOS will announce is the full wake, so until then the Mac counts as asleep.
    let beginsAsleep: Bool

    /// Lives as long as the process, so nothing is ever unregistered.
    ///
    /// - Parameters:
    ///   - register: connects a receiver to macOS and returns the way to answer, or nil if that fails.
    ///     Replaced in tests.
    ///   - isFullyAwake: replaced in tests.
    ///   - willSleep: macOS stays awake until this returns, for up to 30 seconds. Called once at the
    ///     beginning if the Mac `beginsAsleep`, and then nobody waits.
    ///   - didChange: called for changes of power source and thermal pressure.
    init(
        register: (DispatchQueue, @escaping Receiver) -> Answer? = SystemPower.register,
        isFullyAwake: () -> Bool = SystemPower.isFullyAwake,
        willSleep: @escaping @Sendable () async -> Void,
        didWake: @escaping @Sendable () async -> Void,
        didChange: @escaping @Sendable () -> Void
    ) {
        let queue = DispatchQueue(label: "windlet.power")
        // One after the other. If waking up overtook falling asleep, the service would wait for a
        // wake that is already over.
        let (steps, continuation) = AsyncStream<Step>.makeStream()
        let answer = OSAllocatedUnfairLock<Answer?>(initialState: nil)
        let allow: Answer = { identifier in answer.withLock { $0 }?(identifier) }
        // Messages arrive on the same queue, so none of them is handled before the answer is in place.
        (warnsBeforeSleep, beginsAsleep) = queue.sync {
            let registered = register(queue) { message, identifier in
                switch message {
                case Message.canSleep: allow(identifier)
                case Message.willSleep: continuation.yield(.willSleep(identifier: identifier))
                case Message.hasPoweredOn: continuation.yield(.didWake)
                default: break
                }
            }
            answer.withLock { $0 = registered }
            // Asked only after registering, so that a full wake in between is announced.
            let isAsleep = !isFullyAwake()
            if isAsleep { continuation.yield(.willSleep(identifier: nil)) }
            return (registered != nil, isAsleep)
        }
        Task {
            for await step in steps {
                switch step {
                case .willSleep(let identifier):
                    await willSleep()
                    if let identifier { allow(identifier) }
                case .didWake:
                    await didWake()
                }
            }
        }

        var token: Int32 = 0
        notify_register_dispatch(kIOPSNotifyPowerSource, &token, queue) { _ in didChange() }
        // The notification is only sent to processes that have asked for the state once.
        _ = ProcessInfo.processInfo.thermalState
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { _ in didChange() }
    }
}

/// The connection to the part of macOS that puts the Mac to sleep.
enum SystemPower {
    private final class Context: Sendable {
        let receive: PowerEvents.Receiver

        init(receive: @escaping PowerEvents.Receiver) {
            self.receive = receive
        }
    }

    /// Messages arrive on `queue`. Returns nil if macOS refuses.
    static func register(on queue: DispatchQueue, _ receive: @escaping PowerEvents.Receiver) -> PowerEvents.Answer? {
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let context = Unmanaged.passRetained(Context(receive: receive))
        let rootPort = IORegisterForSystemPower(context.toOpaque(), &port, { context, _, message, argument in
            guard let context else { return }
            Unmanaged<Context>.fromOpaque(context).takeUnretainedValue().receive(message, Int(bitPattern: argument))
        }, &notifier)
        guard rootPort != IO_OBJECT_NULL, let port else {
            context.release()
            return nil
        }
        IONotificationPortSetDispatchQueue(port, queue)
        return { IOAllowPowerChange(rootPort, $0) }
    }

    /// False while a sleeping Mac works in the background, with the display off. The kernel goes by the
    /// same bit when it decides whether to announce the next sleep to ordinary processes.
    ///
    /// Apple does not document this property, but `ioreg -r -c IOPMrootDomain -d 1` shows it. Without it the
    /// answer is no, and nothing is taken over before macOS has announced a full wake.
    static func isFullyAwake() -> Bool {
        let domain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard domain != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(domain) }
        let property = IORegistryEntryCreateCFProperty(domain, "System Capabilities" as CFString, nil, 0)
        let capabilities = property?.takeRetainedValue() as? Int ?? 0
        let graphics = 0x2
        return capabilities & graphics != 0
    }
}
