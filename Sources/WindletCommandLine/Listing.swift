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
        if let release = report.lastRelease, !release.isConfirmed || release.isFault {
            lines.append("Last return: \(release.reason.text)")
        }
        lines.append("")

        var rows = report.groups.map { ["\($0.group.title)", $0.celsius.degreesText, "sensor \($0.key)"] }
        rows += report.fans.map { fan in
            var details = "target \(fan.targetRPM.rpmText), range \(fan.minimumRPM.rpmText) to \(fan.maximumRPM.rpmText)"
            if fan.mode != "automatic" { details += ", \(fan.mode)" }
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

    static func simulation(_ record: SimulationRecord) -> String {
        var lines = ["SIMULATION “\(record.scenario)”, seed \(record.seed): \(record.summary)", record.notice, ""]
        lines += columns([["time", "hottest", "fan 1", "fan 2", "in charge", "what happens"]] + rows(record))
        let metrics = record.metrics
        lines += [
            "",
            "Windlet had the fans for \(Duration.seconds(metrics.forcedSeconds).shortText) "
                + "of \(Duration.seconds(metrics.totalSeconds).shortText)"
                + ". It adjusted their speed \(metrics.speedChanges) times"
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
            let authority = switch sample.authority {
            case .macOS: "macOS"
            case .windlet: "Windlet"
            case .returning: "returning"
            case .unconfirmed: "UNCONFIRMED"
            case .otherController: "other app"
            case .unknown: "unknown"
            }
            rows.append([
                time(sample.seconds, isShort), temperature, speeds[0], speeds[1], authority, sample.reason.text,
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
