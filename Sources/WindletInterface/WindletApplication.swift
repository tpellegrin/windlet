import AppKit
import WindletCore

/// The menu bar app as a process: launch, reopen, quit.
@MainActor
public final class WindletApplication: NSObject, NSApplicationDelegate {
    private let shell = AppShell.standard()
    private let startsInSimulation: Bool
    private var statusItem: StatusItemController?
    private var signals: [any DispatchSourceSignal] = []

    private init(startsInSimulation: Bool) {
        self.startsInSimulation = startsInSimulation
    }

    /// - Parameter arguments: `--simulate` opens the app on a simulated Mac.
    public static func run(_ arguments: [String]) {
        if arguments.contains("--help") {
            print("Windlet \(WindletVersion.current), menu bar app\n\n  --simulate   start on a simulated Mac")
            return
        }
        let application = NSApplication.shared
        let delegate = WindletApplication(startsInSimulation: arguments.contains("--simulate"))
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        // The application holds its delegate weakly.
        withExtendedLifetime(delegate) { application.run() }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = StatusItemController(shell: shell)
        self.statusItem = statusItem
        handleSignals()
        let isLoginLaunch = Self.wasOpenedAtLogin()
        Task {
            if startsInSimulation { await shell.enterSimulation() } else { shell.model.start() }
            // A new menu bar item is easy to miss, so opening the app shows what it opened.
            if !isLoginLaunch { await statusItem.show() }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.showWindow()
        return false
    }

    /// Quitting, logging out and shutting down all pass through here, and all of them wait until
    /// the fans say that macOS has them.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard shell.model.canReturn else {
            shell.model.savePendingSettings()
            return .terminateNow
        }
        Task {
            let isConfirmed = await shell.model.prepareToQuit()
            let quits = if isConfirmed { true } else { await askWhetherToQuitAnyway() }
            sender.reply(toApplicationShouldTerminate: quits)
            if !quits { await statusItem?.show() }
        }
        return .terminateLater
    }

    private func askWhetherToQuitAnyway() async -> Bool {
        let isStopUnanswered = shell.model.isStopUnanswered
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = isStopUnanswered
            ? "The fan service has not confirmed that Adaptive is over"
            : "macOS has not confirmed that it has the fans"
        alert.informativeText = shell.model.isSimulation
            ? "This is the simulation. No real fan is affected."
            : (isStopUnanswered
                ? "A working service ends Adaptive within ten seconds after Windlet quits"
                : "The fan service stays, keeps watching and tries again where it safely can")
                + ", but nobody would tell you the result. \(shell.model.report.returnAdvice)"
        alert.addButton(withTitle: "Keep Windlet Open")
        alert.addButton(withTitle: "Quit Anyway")
        NSApplication.shared.activate(ignoringOtherApps: true)
        return await withCheckedContinuation { continuation in
            Self.performOutsideMainQueue { continuation.resume(returning: alert.runModal() == .alertSecondButtonReturn) }
        }
    }

    /// For AppKit calls that wait for the user or for an answer.
    ///
    /// Tasks of the main actor run on the main queue, one after the other. A call that waits inside
    /// one of them, or inside a dispatch handler, holds up all others, including the one it waits for.
    private static func performOutsideMainQueue(_ body: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(body) }
    }

    /// Ctrl-C in a terminal and `kill` quit the same orderly way.
    private func handleSignals() {
        signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { Self.performOutsideMainQueue { NSApplication.shared.terminate(nil) } }
            source.activate()
            return source
        }
    }

    private static func wasOpenedAtLogin() -> Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
