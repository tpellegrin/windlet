/// Tells a persistent problem from a glitch: it must be seen several times, and for a while.
///
/// Both matter. Counting alone would let a burst of early control cycles use up the tolerance
/// within milliseconds; time alone would let two samples a minute apart look like one long failure.
struct Persistence: Sendable {
    static let samples = 3
    static let duration: Duration = .seconds(1)

    private var count = 0
    private var since: MonotonicInstant?

    /// Notes one more bad sample. Returns true once the problem counts as persistent.
    mutating func note(at now: MonotonicInstant) -> Bool {
        count += 1
        let start = since ?? now
        since = start
        return count >= Self.samples && now.since(start) >= Self.duration
    }

    mutating func clear() {
        self = Persistence()
    }
}
