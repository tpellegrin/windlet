import AppKit
import Combine
import SwiftUI

/// The menu bar item: a glance at the state, a click away from everything else.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let shell: AppShell
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    /// The same content for when the menu bar item is out of reach.
    private lazy var window = makeWindow()
    private var updates: AnyCancellable?
    private var shown: (label: MenuBarLabel, title: String)?

    init(shell: AppShell) {
        self.shell = shell
        super.init()

        popover.contentViewController = makeContent()
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self

        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.imagePosition = .imageLeading

        updates = shell.$model
            .map { model in model.objectWillChange.prepend(()) }
            .switchToLatest()
            // The change is announced before it happens, so look at it one turn later.
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
    }

    private func makeContent() -> NSViewController {
        let content = NSHostingController(rootView: PopoverView(shell: shell))
        content.sizingOptions = .preferredContentSize
        return content
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: makeContent())
        window.title = "Windlet"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    // MARK: - Showing and closing

    /// Opens the popover, or a window if the menu bar has no room for the item.
    func show() async {
        guard !popover.isShown else { return }
        guard await isItemInMenuBar(), let button = item.button else { return showWindow() }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        guard popover.isShown else { return showWindow() }
        NSApplication.shared.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        shell.model.setVisible(true)
    }

    func showWindow() {
        popover.performClose(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        shell.model.setVisible(true)
    }

    /// The item appears a moment after launch. It may also never appear, for instance when a
    /// crowded menu bar meets a camera housing.
    private func isItemInMenuBar() async -> Bool {
        for _ in 0..<30 {
            if let frame = item.button?.window?.frame, frame.height > 0,
               NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Only the window closes. A session goes on until it is ended.
    func popoverDidClose(_ notification: Notification) { shell.model.setVisible(false) }
    func windowWillClose(_ notification: Notification) { shell.model.setVisible(false) }

    // MARK: - The item

    private func update() {
        let model = shell.model
        let presentation = model.presentation
        let label = MenuBarLabel(
            report: model.report,
            presentation: presentation,
            showsTemperature: model.settings.showsTemperatureInMenuBar
        )
        let previous = shown
        guard previous?.label != label || previous?.title != presentation.title else { return }
        shown = (label, presentation.title)

        if let button = item.button {
            let image = NSImage(systemSymbolName: label.symbol, accessibilityDescription: nil)
            image?.isTemplate = true
            button.image = image
            button.title = label.text
            button.toolTip = label.spokenText
            button.setAccessibilityLabel(label.spokenText)
        }
        if let previous, previous.title != presentation.title {
            announce(presentation)
            // The one situation that needs a person. Do not leave it to a small symbol.
            if presentation.tone == .fault { Task { await show() } }
        }
    }

    private func announce(_ presentation: Presentation) {
        guard popover.isShown || presentation.tone == .fault else { return }
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: "\(presentation.title). \(presentation.text)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    @objc private func clicked() {
        let event = NSApplication.shared.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            Task { await show() }
        }
    }

    /// The two things that should never be more than a click away.
    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: shell.model.presentation.title, action: nil, keyEquivalent: "").isEnabled = false
        let giveBack = menu.addItem(
            withTitle: shell.model.presentation.returnTitle, action: #selector(returnToSystem), keyEquivalent: ""
        )
        giveBack.target = self
        giveBack.isEnabled = shell.model.canReturn
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Windlet", action: #selector(NSApplication.terminate), keyEquivalent: "")
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func returnToSystem() {
        Task { await shell.model.returnToSystem() }
    }
}
