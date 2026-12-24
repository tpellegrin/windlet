/// Numbers as people read them. Used by every message, so the app, the CLI and the log agree.
///
/// None of this may trap. It runs inside the fan service, and the system's accessibility code asks
/// for descriptions of values such as NaN.
extension Double {
    /// Rounded to a whole number. Nil for values that have none.
    public var wholeNumber: Int? { Int(exactly: rounded()) }

    /// "70 °C", with a non-breaking space.
    public var degreesText: String { wholeNumber.map { "\($0)\u{00A0}°C" } ?? "–" }

    /// "5,348 RPM"
    public var rpmText: String {
        guard let whole = wholeNumber else { return "–" }
        guard whole >= 1000 else { return "\(whole)\u{00A0}RPM" }
        let rest = String(whole % 1000)
        return "\(whole / 1000)," + String(repeating: "0", count: 3 - rest.count) + rest + "\u{00A0}RPM"
    }

    /// "0.5", always with one decimal.
    public var tenthsText: String {
        guard let tenths = (self * 10).wholeNumber else { return "–" }
        return "\(tenths < 0 ? "-" : "")\(abs(tenths) / 10).\(abs(tenths) % 10)"
    }
}

extension Duration {
    /// "45 s", "12 min" or "1 h 30 min", rounded up so that a countdown never shows zero.
    public var shortText: String {
        let seconds = max(1, inSeconds.rounded(.up).wholeNumber ?? 1)
        if seconds < 120 { return "\(seconds)\u{00A0}s" }
        let minutes = (seconds + 59) / 60
        if minutes < 60 { return "\(minutes)\u{00A0}min" }
        let hours = "\(minutes / 60)\u{00A0}h"
        return minutes % 60 == 0 ? hours : hours + " \(minutes % 60)\u{00A0}min"
    }
}
