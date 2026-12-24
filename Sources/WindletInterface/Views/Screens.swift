import SwiftUI
import WindletCore

/// Setting up and removing the privileged part, with a word on what it is.
struct FanServiceScreen: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The fan service").font(.headline)
            Text(
                """
                Reading temperatures needs no special rights. Changing fan speeds needs a small service \
                that runs as root. An administrator allows it in System Settings; Windlet never sees \
                the password. The service returns the fans to macOS whenever this app quits or stops \
                responding.
                """
            )
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            switch model.setupState {
            case .notOffered:
                Text("This build has no fan service.")
            case .notRegistered:
                Button("Set Up Fan Service") { model.registerService() }
            case .awaitingApproval:
                Text("Waiting for approval under Login Items in System Settings.").font(.callout)
                HStack {
                    Button("Open Settings") { model.openSystemSettings() }
                    removal
                }
            case .enabled:
                Text("Allowed by an administrator.").font(.callout)
                removal
            }
        }
    }

    private var removal: some View {
        Button("Remove Fan Service") { Task { await model.removeService() } }
            .help("Returns the fans to macOS first, then removes the service")
    }
}

/// The deliberate extra step of a validation build.
struct SupervisionScreen: View {
    @ObservedObject var model: AppModel
    let done: () -> Void
    @ViewState private var isPresent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Validation build").font(.headline)
            Text(
                """
                Fan control on this Mac has not been validated yet. Follow docs/validation.md, stay at \
                the Mac and watch both fans. The session ends by itself after \
                \(Compatibility.supervisedSessionLimit.shortText).
                """
            )
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Toggle("I am at this Mac and will watch the fans", isOn: $isPresent)
            Button("Start Supervised Session") {
                Task {
                    await model.startAdaptive(isSupervised: true)
                    done()
                }
            }
            .disabled(!isPresent || model.isStarting)
        }
    }
}

struct AboutScreen: View {
    private static let license = Bundle.main.url(forResource: "LICENSE", withExtension: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Windlet \(WindletVersion.current)").font(.headline)
            Text("Adaptive fan control for Apple silicon Macs, \(BuildProfile.current.title).")
            Text("Based on macfan by Jeamee. MIT License, Copyright (c) 2026 Jeamee.")
            HStack {
                Link("macfan on GitHub", destination: URL(string: "https://github.com/Jeamee/macfan")!)
                if let license = Self.license { Button("License") { NSWorkspace.shared.open(license) }.buttonStyle(.link) }
            }
            Text("Windlet sends nothing over the network.").foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}
