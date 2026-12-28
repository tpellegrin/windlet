import SwiftUI
import WindletClient
import WindletCore

/// Preferences for Adaptive. Changing them never starts or ends a session.
struct AdaptiveSettingsView: View {
    @ObservedObject var model: AppModel
    @ViewState var showsOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Target")
                if isTargetPaused { Text("not used during maximum cooling").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(model.policy.targetCelsius.degreesText).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(
                value: Binding(get: { model.policy.targetCelsius }, set: { model.setTarget($0) }),
                in: AdaptivePolicy.targetRange
            )
            .accessibilityLabel("Target temperature")
            .accessibilityValue(model.policy.targetCelsius.degreesText)
            .help("What Adaptive aims for while it has the fans. A preference, not a guaranteed limit.")
            DisclosureGroup("Options", isExpanded: $showsOptions) { options.padding(.top, 6) }
        }
        .controlSize(.small)
    }

    private var isTargetPaused: Bool {
        model.report.phase == .protecting && model.report.session?.effectiveTarget == nil
    }

    /// With real speeds, because a share of the usable range is not a share of the maximum speed.
    nonisolated static func explainQuiet(_ fans: [StatusReport.Fan]) -> String {
        let limits = fans.compactMap { fan in fan.usualQuietLimitRPM.map { "\($0.rpmText) for \(fan.name)" } }
        let limit = limits.isEmpty ? "60 % of each fan's range" : limits.joined(separator: " and ")
        return "Speeds up more slowly, normally to at most \(limit), or to what macOS already used if that is more. "
            + "Maximum cooling ignores this."
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { model.policy.style == .quiet }, set: { model.setQuiet($0) })) {
                Text("Quiet")
                Text(Self.explainQuiet(model.report.fans))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Also on battery power", isOn: Binding(
                get: { model.policy.runsOnBattery },
                set: { model.setRunsOnBattery($0) }
            ))
            Picker("Stop after", selection: Binding(get: { model.settings.timeLimit }, set: { model.setTimeLimit($0) })) {
                Text("I stop it").tag(Double?.none)
                ForEach(Settings.timeLimits, id: \.self) { limit in
                    Text(Duration.seconds(limit).shortText).tag(Double?.some(limit))
                }
            }
            .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
