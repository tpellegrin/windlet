import Foundation
import WindletClient
import WindletCore
import WindletSimulation

/// Plain text for people. Scripts should use `--json`; these layouts may change.
enum Listing {
    static func status(_ report: StatusReport) -> String {
        var lines = ["\(report.sourceTitle): \(report.stateTitle)", ""]
        lines.append(report.authorityText)
        if report.message.text != report.authorityText { lines.append(report.message.text) }
        if let session = report.session {
            var text = "Target \(session.configuredTarget.degreesText)"
            if session.style == .quiet { text += ", quiet" }
            if let remaining = session.secondsRemaining { text += ", ends in \(Duration.seconds(remaining).shortText)" }
            lines.append(text + ".")
        }
        if let change = report.transitions.last { lines.append("\(change.text) \(change.reason.text)") }
        lines.append("")

        var rows = report.groups.map { ["\($0.group.title)", $0.celsius.degreesText, "sensor \($0.key)"] }
        if let coverage = report.coverage, !coverage.isComplete {
            rows.append(["Sensors", "\(coverage.usable) of \(coverage.required)", "the hottest may be missing"])
        }
        rows += report.fans.map { fan in
            var details = "target \(fan.targetRPM.rpmText), range \(fan.minimumRPM.rpmText) to \(fan.maximumRPM.rpmText)"
            if let limit = fan.quietLimitRPM { details += ", quiet up to \(limit.rpmText)" }
            if !["automatic", "system"].contains(fan.mode) { details += ", \(fan.mode)" }
            return [fan.name, fan.actualRPM.rpmText, details]
        }
        if rows.isEmpty { rows = [["No readings", "", ""]] }
        lines += columns(rows)
        lines.append("")
        lines.append("Thermal pressure is \(report.thermalPressure.rawValue). Power: \(report.powerSource.rawValue).")
        if let blocker = report.controlBlockers.first { lines.append("Adaptive is not available. \(blocker.text)") }
        return lines.joined(separator: "\n")
    }

    static func diagnosis(_ diagnosis: Diagnosis) -> String {
        let marks: [Diagnosis.Level: String] = [.ok: "ok", .note: "note", .problem: "PROBLEM"]
        let rows = diagnosis.findings.map { [marks[$0.level] ?? "", $0.subject, $0.text] }
        return (columns(rows) + ["", "Nothing was changed."]).joined(separator: "\n")
    }

    static func scenarios() -> String {
        columns(Scenario.all.map { [$0.name, $0.summary] }).joined(separator: "\n")
    }

    static func recording(_ recording: Recording) -> String {
        let start = recording.start, samples = recording.samples
        let time = Date.ISO8601FormatStyle(dateTimeSeparator: .space).format(start.time)
        var lines = [
            "\(start.label ?? "Recording"): \(Duration.seconds(recording.seconds).shortText) from \(time)",
            "Windlet \(start.version), \(start.profile.title), revision \(start.revision ?? "unknown")",
            "\(start.model), macOS \(start.systemVersion) (\(start.systemBuild))",
            "",
        ]

        func row(_ name: String, _ values: [Double], _ text: (Double) -> String) -> [String] {
            guard let spread = Recording.Spread(values) else { return [name, "–", "–", "–"] }
            return [name, text(spread.median), text(spread.high), text(spread.highest)]
        }
        func degrees(_ value: Double) -> String { value.tenthsText + "\u{00A0}°C" }
        lines += columns(
            [["", "median", "95 %", "highest"]]
                + [
                    row("CPU", samples.compactMap(\.cpu), degrees),
                    row("GPU", samples.compactMap(\.gpu), degrees),
                    row("Hottest", samples.compactMap(\.hottest), degrees),
                ]
                + recording.fanNames.map { name in
                    row(name, samples.compactMap { $0.fans.first { $0.name == name }?.rpm }, \.rpmText)
                }
        )
        lines += [""] + columns([
            ["In charge", shares(samples.map { inCharge($0.inCharge) })],
            ["Fan modes", shares(samples.flatMap { $0.fans.map(\.mode) })],
            ["Pressure", shares(samples.map(\.pressure.rawValue))],
            ["Power", shares(samples.map(\.power.rawValue))],
            ["Samples", "\(samples.count), " + (
                recording.incompleteSamples == 0 ? "all complete" : "\(recording.incompleteSamples) of them incomplete"
            )],
        ])
        let concerns = recording.concerns
        lines += concerns.isEmpty
            ? ["", "Nothing speaks against using it as a baseline."]
            : ["", "Not a clean baseline:"] + concerns.map { "  " + $0 }
        return lines.joined(separator: "\n")
    }

    /// "nominal 97 %, fair 3 %". Says 100 % only if there is nothing else.
    private static func shares(_ values: [String]) -> String {
        guard !values.isEmpty else { return "–" }
        let counts = Dictionary(grouping: values, by: \.self).mapValues(\.count)
        return counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { name, count in
            let share = count == values.count ? 100 : min(99, max(1, (Double(count) / Double(values.count) * 100).wholeNumber ?? 1))
            return "\(name) \(share)\u{00A0}%"
        }.joined(separator: ", ")
    }

    private static func inCharge(_ authority: StatusReport.Authority) -> String {
        switch authority {
        case .macOS: "macOS"
        case .windlet: "Windlet"
        case .returning: "returning"
        case .unconfirmed: "UNCONFIRMED"
        case .otherController: "other app"
        case .unknown: "unknown"
        }
    }

    static func simulation(_ record: SimulationRecord) -> String {
        var lines = ["SIMULATION “\(record.scenario)”, seed \(record.seed): \(record.summary)", record.notice, ""]
        lines += columns([["time", "hottest", "fan 1", "fan 2", "in charge", "what happens"]] + rows(record))
        let metrics = record.metrics
        // To the second: the few milliseconds that readings take must not turn 23 minutes into 24.
        func length(_ seconds: Double) -> String { Duration.seconds(seconds.rounded()).shortText }
        lines += [
            "",
            metrics.forcedSeconds == 0
                ? "macOS had the fans the whole time, \(length(metrics.totalSeconds))."
                : "Windlet had the fans for \(length(metrics.forcedSeconds)) of \(length(metrics.totalSeconds))."
                    + " It adjusted their speed \(metrics.speedChanges) times"
                    + " and changed direction \(metrics.reversals) times.",
            record.macOSHasFans
                ? "At the end macOS has both simulated fans."
                : "At the end macOS does NOT have both simulated fans.",
        ]
        return lines.joined(separator: "\n")
    }

    /// Events as they happened, with regular samples in between.
    private static func rows(_ record: SimulationRecord) -> [[String]] {
        let length = record.samples.last?.seconds ?? 0
        let interval = max(1, (length / 16 / 30).rounded(.up) * 30)
        var rows: [[String]] = []
        var events = record.events[...]
        var nextSample = 0.0
        var lastReason = ""
        let isShort = length < 600
        for sample in record.samples {
            while events.startIndex < sample.eventCount, let event = events.popFirst() {
                rows.append(row(for: event, isShort))
            }
            let isNews = sample.reason.code != lastReason && isShort
            guard sample.seconds >= nextSample || isNews else { continue }
            lastReason = sample.reason.code
            nextSample = sample.seconds + interval
            let speeds = sample.fanRPM.map(\.rpmText) + ["", ""]
            let temperature = sample.hottest.map { "\($0.group.title) \($0.celsius.degreesText)" } ?? "unknown"
            rows.append([
                time(sample.seconds, isShort), temperature, speeds[0], speeds[1], inCharge(sample.authority),
                sample.reason.text,
            ])
        }
        rows += events.map { row(for: $0, isShort) }
        return rows
    }

    private static func row(for event: SimulationRecord.Event, _ showsTenths: Bool) -> [String] {
        [time(event.seconds, showsTenths), "", "", "", "", "> \(event.text)"]
    }

    private static func time(_ seconds: Double, _ showsTenths: Bool) -> String {
        let tenths = Int(seconds * 10)
        let text = "\(tenths / 600):" + String(format: "%02d", tenths / 10 % 60)
        return showsTenths ? text + ".\(tenths % 10)" : text
    }

    /// Pads every column but the last to a common width.
    private static func columns(_ rows: [[String]]) -> [String] {
        let count = rows.map(\.count).max() ?? 0
        let widths = (0..<count).map { column in rows.map { $0.indices.contains(column) ? $0[column].count : 0 }.max() ?? 0 }
        return rows.map { row in
            let cells = row.enumerated().map { index, cell in
                index == count - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }
            return "  " + cells.joined(separator: "  ")
        }
    }
}
