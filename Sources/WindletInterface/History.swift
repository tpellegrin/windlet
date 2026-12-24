import WindletCore

/// The last ten minutes as the app saw them. Kept in memory only.
struct History: Sendable {
    struct Point: Identifiable, Hashable, Sendable {
        let id: Int
        /// Seconds on the app's own clock.
        let time: Double
        /// Points with the same number belong to one unbroken line.
        let stretch: Int
        let hottest: Double
        let fans: [Double]
        /// Present while a session is armed.
        let target: Double?
    }

    static let span = 600.0
    private static let spacing = 1.8
    private static let longestStep = 10.0

    private(set) var points: [Point] = []
    private var nextID = 0
    private var stretch = 0

    /// Adds the readings of `report`. Without readings the line stops instead of guessing.
    mutating func add(_ report: StatusReport, at time: Double) {
        points.removeAll { $0.time < time - Self.span }
        guard report.phase != .unavailable, let hottest = report.hottest?.celsius, !report.fans.isEmpty else {
            if points.last?.stretch == stretch { stretch += 1 }
            return
        }
        if let last = points.last {
            guard time - last.time >= Self.spacing else { return }
            if last.stretch == stretch, time - last.time > Self.longestStep { stretch += 1 }
        }
        points.append(Point(
            id: nextID,
            time: time,
            stretch: stretch,
            hottest: hottest,
            fans: report.fans.map(\.actualRPM),
            target: report.session?.configuredTarget
        ))
        nextID += 1
    }

    func nearest(to time: Double) -> Point? {
        points.min { abs($0.time - time) < abs($1.time - time) }
    }
}
