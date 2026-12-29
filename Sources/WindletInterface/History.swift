import WindletCore

/// The last ten minutes as the app saw them. Kept in memory only.
struct History: Sendable {
    /// One thing that is followed over time. A fan is known by its number and not by its place in a
    /// report, so a fan that is missing leaves a gap instead of lending its line to the next one.
    enum Series: Hashable, Sendable {
        case hottest
        /// Present while a session is armed.
        case target
        case fan(Int)
    }

    struct Value: Hashable, Sendable {
        let number: Double
        /// Values with the same line belong together without a gap. No two series share a line.
        let line: Int
    }

    struct Point: Identifiable, Hashable, Sendable {
        let id: Int
        /// Seconds on the app's own clock.
        let time: Double
        let values: [Series: Value]

        subscript(series: Series) -> Double? { values[series]?.number }
    }

    /// A moment at which the fans verifiably changed hands.
    struct Mark: Identifiable, Hashable, Sendable {
        let id: Int
        let time: Double
        let kind: StatusReport.Transition.Kind
    }

    static let span = 600.0
    private static let spacing = 1.8
    private static let longestStep = 10.0

    private(set) var points: [Point] = []
    private(set) var marks: [Mark] = []
    private var nextID = 0
    private var lineCount = 0
    /// The lines that the next value may continue, and when they were last extended.
    private var open: [Series: (line: Int, time: Double)] = [:]

    /// Adds the readings of `report`. Whatever it does not contain stops its line instead of guessing.
    mutating func add(_ report: StatusReport, at time: Double) {
        points.removeAll { $0.time < time - Self.span }
        addMarks(report.transitions, at: time)

        let readings = Self.readings(report)
        open = open.filter { readings[$0.key] != nil }
        if let last = points.last, time - last.time < Self.spacing { return }
        guard !readings.isEmpty else { return }
        var values: [Series: Value] = [:]
        for (series, number) in readings {
            var line = lineCount
            if let current = open[series], time - current.time <= Self.longestStep {
                line = current.line
            } else {
                lineCount += 1
            }
            open[series] = (line, time)
            values[series] = Value(number: number, line: line)
        }
        points.append(Point(id: nextID, time: time, values: values))
        nextID += 1
    }

    private static func readings(_ report: StatusReport) -> [Series: Double] {
        guard report.phase != .unavailable, !report.fans.isEmpty else { return [:] }
        var readings: [Series: Double] = [:]
        // Absent while a sensor is missing. The highest of the others could look like cooling.
        readings[.hottest] = report.hottest?.celsius
        readings[.target] = report.session?.configuredTarget
        for fan in report.fans { readings[.fan(fan.index)] = fan.actualRPM }
        return readings
    }

    private mutating func addMarks(_ transitions: [StatusReport.Transition], at time: Double) {
        marks.removeAll { $0.time < time - Self.span }
        for change in transitions where change.kind == .tookOver || change.kind == .returned {
            guard change.secondsAgo < Self.span, !marks.contains(where: { $0.id == change.id }) else { continue }
            marks.append(Mark(id: change.id, time: time - change.secondsAgo, kind: change.kind))
        }
    }

    func values(_ series: Series) -> [Double] { points.compactMap { $0[series] } }

    func nearest(to time: Double) -> Point? {
        points.min { abs($0.time - time) < abs($1.time - time) }
    }
}
