import SwiftUI
import WindletCore

/// The hottest reading with its source, and what each fan really does.
struct ReadingsView: View {
    let report: StatusReport

    /// While a sensor is missing, the hottest one that is left only says how hot it is at least.
    private var isPartial: Bool { report.coverage?.isComplete == false }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                if let hottest = report.hottest {
                    Text(hottest.celsius.degreesText).font(.system(size: 28, weight: .semibold))
                    Text("\(hottest.group.title), hottest")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Sensor \(hottest.key)" + (report.coverage.map { ", of \($0.required)" } ?? ""))
                } else {
                    Text("–").font(.system(size: 28, weight: .semibold)).accessibilityLabel("Hottest temperature unknown")
                    if isPartial, let coverage = report.coverage {
                        Text("Only \(coverage.summary)")
                            .font(.caption)
                            .help("The hottest sensor may be among those that are missing.")
                    }
                }
                ForEach(report.groups.filter { $0.group != report.hottest?.group }, id: \.group) { reading in
                    Text("\(reading.group.title) \(isPartial ? "at least " : "")\(reading.celsius.degreesText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Sensor \(reading.key)")
                }
            }
            .accessibilityElement(children: .combine)
            VStack(spacing: 8) {
                ForEach(report.fans, id: \.index) { FanRow(fan: $0) }
            }
        }
    }
}

private struct FanRow: View {
    let fan: StatusReport.Fan

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(fan.name)
                Spacer()
                Text(fan.actualRPM.rpmText).monospacedDigit()
            }
            .font(.callout)
            GeometryReader { geometry in
                let share = min(max(fan.actualRPM / fan.maximumRPM, 0), 1)
                Capsule().fill(Palette.fan(fan.index).opacity(0.2))
                Capsule().fill(Palette.fan(fan.index)).frame(width: geometry.size.width * share)
            }
            .frame(height: 4)
            .accessibilityHidden(true)
            Text("target \(fan.targetRPM.rpmText)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        // After combining. Otherwise every part brings its own copy and VoiceOver reads all of them.
        .help("Range \(fan.minimumRPM.rpmText) to \(fan.maximumRPM.rpmText)")
    }
}
