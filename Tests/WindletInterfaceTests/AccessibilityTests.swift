import AppKit
import SwiftUI
import Testing
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService
@testable import WindletSimulation

/// What VoiceOver says, and what the keyboard can do.
@MainActor
@Suite(.serialized) struct AccessibilityTests {
    private func window(_ rig: Rig, screen: ModelView.Screen = .overview) -> NSWindow {
        let shell = AppShell(loginItem: FakeLoginItem()) { rig.model }
        return Snapshot.window(ModelView(shell: shell, model: rig.model, screen: screen).frame(width: 320), dark: false)
    }

    /// Each of these looks different, and each has to sound different, too.
    enum Situation: CaseIterable, Sendable {
        case monitoring, waiting, adaptive, protecting, returning, unconfirmed, stopNotConfirmed, otherController, partial
    }

    private func rig(in situation: Situation) async -> Rig {
        let needsNoService = [Situation.monitoring, .otherController, .partial].contains(situation)
        let rig = Rig(needsNoService ? .monitoringOnly : .signed)
        rig.mac.setTemperatures(cpu: 60, gpu: 50)
        if situation == .partial { rig.mac.configure { $0.missingSensors = ["Tp01"] } }
        await rig.start()
        switch situation {
        case .monitoring, .partial:
            await rig.run(for: 4)
        case .waiting:
            await rig.model.startAdaptive()
            await rig.run(for: 4)
        case .adaptive:
            await rig.takeOver()
        case .protecting:
            await rig.takeOver()
            rig.mac.setConditions { $0.pressure = .serious }
            await rig.run(for: 4)
        case .returning:
            await rig.takeOver()
            rig.mac.configure { $0.ignoresReturnOf = [1] }
            await rig.model.returnToSystem()
        case .unconfirmed:
            await rig.takeOver()
            rig.mac.configure { $0.ignoresReturnOf = [1] }
            await rig.model.returnToSystem()
            await rig.run(for: 20)
        case .stopNotConfirmed:
            await rig.takeOver()
            rig.wire.failure = .timedOut
            await rig.model.returnToSystem()
        case .otherController:
            rig.mac.takeFansElsewhere(rpm: 3500)
            await rig.run(for: 4)
        }
        return rig
    }

    private static let titles: [Situation: String] = [
        .monitoring: "System", .waiting: "Adaptive, waiting", .adaptive: "Adaptive", .protecting: "Maximum cooling",
        .returning: "Returning to System", .unconfirmed: "Return not confirmed", .stopNotConfirmed: "Stop not confirmed",
        .otherController: "Other controller", .partial: "System",
    ]

    @Test(.enabled("macOS describes views here") { await SpokenElement.isAvailable() }, arguments: Situation.allCases)
    func everythingImportantIsSaid(situation: Situation) async throws {
        let rig = await rig(in: situation)
        let shown = rig.model.presentation
        #expect(shown.title == Self.titles[situation])
        let elements = SpokenElement.all(in: window(rig))

        let headings = elements.filter { $0.role == "AXHeading" }
        #expect(headings.count == 1, "\(headings)")
        #expect(headings.first?.text.hasPrefix(shown.title) == true)
        #expect(headings.first?.text.contains(shown.text) == true, "\(headings)")
        #expect((headings.first?.text.contains("Monitoring only") == true) == (shown.tag != nil))

        for control in elements where control.isControl {
            #expect(!control.text.isEmpty, "a control without a name: \(control)")
        }
        #expect(elements.contains { $0.role == "AXButton" && $0.text == shown.returnTitle } == rig.model.canReturn)
        for hint in elements.map(\.hint) where !hint.isEmpty {
            let parts = hint.split(separator: ", ")
            #expect(Set(parts).count == parts.count, "says the same thing twice: \(hint)")
        }

        let spoken = elements.map(\.text)
        for fan in rig.model.report.fans {
            #expect(spoken.contains { $0.contains(fan.name) && $0.contains(fan.actualRPM.rpmText) })
        }
        if let change = shown.lastChange { #expect(spoken.contains(change)) }
        let coverage = spoken.filter { $0.contains("13 of 14 sensors") }
        #expect(coverage.isEmpty == (situation != .partial))
    }

    // MARK: - Keyboard

    private func press(_ character: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) -> Bool {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code
        )
        return event.map(window.performKeyEquivalent) ?? false
    }

    /// The way back has a key in every state that offers it.
    @Test(arguments: [Situation.waiting, .adaptive, .unconfirmed])
    func commandRReturnsToSystem(situation: Situation) async throws {
        let rig = await rig(in: situation)
        rig.mac.configure { $0 = SimulatedMac.Faults() }
        #expect(press("r", code: 15, .command, in: window(rig)))
        for _ in 0..<200 where rig.model.canReturn {
            await rig.run(for: 0.5)
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(!rig.model.canReturn)
        #expect(rig.model.report.authority == .macOS)
    }

    @Test func escapeGoesBack() async throws {
        let rig = Rig(.signed)
        await rig.start()
        let window = window(rig, screen: .fanService)
        let before = try #require(Snapshot.picture(of: window)?.tiffRepresentation)
        #expect(press("\u{1b}", code: 53, in: window))
        Snapshot.settle()
        #expect(Snapshot.picture(of: window)?.tiffRepresentation != before, "another screen")
        #expect(!press("\u{1b}", code: 53, in: window), "nothing left to go back from")
    }
}
