/// A point on a clock that never goes backwards and keeps counting while the Mac sleeps.
///
/// The core never reads a clock. Callers pass instants in, so tests control time completely.
public struct MonotonicInstant: Hashable, Comparable, Codable, Sendable {
    /// Time since an arbitrary origin. Only differences between instants of the same clock mean anything.
    public let offset: Duration

    public init(_ offset: Duration) {
        self.offset = offset
    }

    public static func seconds(_ value: Double) -> MonotonicInstant {
        MonotonicInstant(.seconds(value))
    }

    /// Time from `earlier` to this instant. Negative if `earlier` is actually later.
    public func since(_ earlier: MonotonicInstant) -> Duration {
        offset - earlier.offset
    }

    public static func + (instant: MonotonicInstant, duration: Duration) -> MonotonicInstant {
        MonotonicInstant(instant.offset + duration)
    }

    public static func < (left: MonotonicInstant, right: MonotonicInstant) -> Bool {
        left.offset < right.offset
    }
}

public protocol MonotonicClock: Sendable {
    func now() -> MonotonicInstant
}

extension Duration {
    public var inSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
