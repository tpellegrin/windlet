import SwiftUI
import WindletCore
import WindletSimulation

/// Everything the app shows. Closing it changes nothing about a running session.
struct PopoverView: View {
    @ObservedObject var shell: AppShell

    var body: some View {
        ModelView(shell: shell, model: shell.model)
            .id(ObjectIdentifier(shell.model))
            .frame(width: 320)
    }
}

struct ModelView: View {
    enum Screen { case overview, fanService, supervision, about }

    let shell: AppShell
    @ObservedObject var model: AppModel
    @ViewState var screen = Screen.overview

    var body: some View {
        let presentation = model.presentation
        VStack(alignment: .leading, spacing: 12) {
            if model.isSimulation { SimulationBanner() }
            StateHeader(presentation: presentation)
            switch screen {
            case .overview: overview
            case .fanService: FanServiceScreen(model: model)
            case .supervision: SupervisionScreen(model: model) { screen = .overview }
            case .about: AboutScreen()
            }
            if let notice = model.notice { NoticeView(text: notice, dismiss: model.dismissNotice) }
            Divider()
            FooterView(shell: shell, model: model, presentation: presentation, screen: $screen)
        }
        .padding(14)
    }

    @ViewBuilder private var overview: some View {
        ChangesView(presentation: model.presentation)
        if model.report.phase != .unavailable {
            ReadingsView(report: model.report)
            HistoryView(history: model.history, now: model.now, report: model.report)
        }
        if showsSettings { AdaptiveSettingsView(model: model) }
        if let simulation = shell.simulation { SimulationPanel(simulation: simulation) }
    }
}

extension ModelView {
    /// While a session exists or could be started. Not in a fault, when only the way back matters.
    private var showsSettings: Bool {
        switch model.presentation.action {
        case .startAdaptive, .confirmPresence: true
        default: model.canReturn && model.presentation.tone != .fault
        }
    }
}

/// The state in words first. Symbol and color only repeat what the title says.
private struct StateHeader: View {
    let presentation: Presentation

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: presentation.symbol)
                .font(.title2)
                .foregroundStyle(presentation.tone.color)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(presentation.title).font(.headline)
                    if let tag = presentation.tag {
                        Text(tag)
                            .font(.caption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text(presentation.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// What happens next by itself, and what happened last.
private struct ChangesView: View {
    let presentation: Presentation

    var body: some View {
        if presentation.timeLimit != nil || presentation.lastChange != nil {
            VStack(alignment: .leading, spacing: 3) {
                if let text = presentation.timeLimit { Label(text, systemImage: "timer") }
                if let text = presentation.lastChange { Label(text, systemImage: "clock") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SimulationBanner: View {
    var body: some View {
        Label {
            Text("Simulation").bold() + Text(". These fans are not real.")
        } icon: {
            Image(systemName: "testtube.2")
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}

private struct NoticeView: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Label(text, systemImage: "info.circle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss message")
        }
    }
}

/// The same on every screen, so the way back to System is always in the same place.
private struct FooterView: View {
    let shell: AppShell
    @ObservedObject var model: AppModel
    let presentation: Presentation
    @Binding var screen: ModelView.Screen

    var body: some View {
        HStack {
            if model.canReturn {
                Button { Task { await model.returnToSystem() } } label: {
                    Text(presentation.returnTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r")
                .help("End Adaptive and leave the fans to macOS (⌘R)")
                .accessibilityHint("Ends Adaptive and leaves the fans to macOS")
            } else if screen == .overview {
                action.frame(maxWidth: .infinity)
            } else {
                Button { screen = .overview } label: { Text("Back").frame(maxWidth: .infinity) }
                    .keyboardShortcut(.cancelAction)
            }
            OptionsMenu(shell: shell, model: model, screen: $screen)
        }
        .controlSize(.large)
    }

    @ViewBuilder private var action: some View {
        switch presentation.action {
        case .startAdaptive:
            button("Start Adaptive") { Task { await model.startAdaptive() } }.disabled(model.isStarting)
        case .confirmPresence:
            button("Start Adaptive…") { screen = .supervision }
        case .setUpService:
            button("Set Up Fan Service…") { screen = .fanService }
        case .openSystemSettings:
            button("Open System Settings") { model.openSystemSettings() }
        case .trySimulation:
            button("Try the Simulation") { Task { await shell.enterSimulation() } }
        case nil:
            Spacer()
        }
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
    }
}

private struct OptionsMenu: View {
    let shell: AppShell
    @ObservedObject var model: AppModel
    @Binding var screen: ModelView.Screen
    @ViewState private var opensAtLogin = false

    var body: some View {
        Menu {
            Toggle("Show Temperature in Menu Bar", isOn: Binding(
                get: { model.settings.showsTemperatureInMenuBar },
                set: { model.setShowsTemperatureInMenuBar($0) }
            ))
            if shell.loginItem.isEnabled != nil {
                Toggle("Open at Login", isOn: Binding(
                    get: { opensAtLogin },
                    set: { opensAtLogin = shell.setOpensAtLogin($0) }
                ))
            }
            Divider()
            if model.setupState != .notOffered {
                Button("Fan Service…") { screen = .fanService }
            }
            if shell.simulation == nil {
                Button("Try the Simulation") { Task { await shell.enterSimulation() } }.disabled(model.canReturn)
            } else {
                Button("Leave the Simulation") { shell.leaveSimulation() }
            }
            Button("About Windlet") { screen = .about }
            Divider()
            Button("Quit Windlet") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More options")
        .onAppear { opensAtLogin = shell.loginItem.isEnabled ?? false }
    }
}
