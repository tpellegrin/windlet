import WindletCore

/// The return of the fans to macOS, tracked until the fans themselves confirm it.
///
/// Three things are kept apart for every fan, because none of them proves the next: a command was tried,
/// the firmware accepted it, and a look found the fan with macOS. Only looks can end a return, and it
/// takes two complete ones in a row.
struct Handoff {
    /// Empty as long as nobody knows which fans Windlet may have had.
    var fans: [FanID]
    /// The boot in which Windlet had them, as far as anyone knows.
    let bootSession: String?
    /// When the reason for the return came up. Durations count from here.
    private(set) var requestedAt: MonotonicInstant
    private(set) var startedAt: MonotonicInstant
    var nextStep: MonotonicInstant
    var attempts = 0
    var lateAttempts = 0
    var firstAttemptAt: MonotonicInstant?
    /// Whether every fan answered at the last look.
    private(set) var isInContact = true
    /// When the first of an unbroken row of complete looks had found macOS with every fan.
    private(set) var automaticSince: MonotonicInstant?

    /// Fans that macOS has had again after a return that the firmware accepted.
    ///
    /// If such a fan is forced later, another app may have taken it, or the one look was wrong and it never
    /// went back. Every look is the same in both cases, so none can tell them apart.
    private(set) var cameBack: Set<FanID>
    /// What the stored record says about that.
    var recordedCameBack: Set<FanID>
    var hasReportedRecordFailure = false
    /// Since when at least one of them has been out again. Counts from the last attempt.
    private(set) var contestedSince: MonotonicInstant?

    /// Fans whose return the firmware has accepted. That says what was sent, not what came of it.
    private var accepted: Set<FanID> = []
    /// What the last look that could be read found. Missing before the first one.
    private var lastSeen: [FanID: FanMode] = [:]
    /// Contested fans that someone has asked for once more.
    private var askedFor: Set<FanID> = []
    private var timesAsked = 0

    /// - Parameter cameBack: what an earlier process has already seen and written down.
    init(
        fans: [FanID], bootSession: String?, cameBack: [FanID] = [], requestedAt: MonotonicInstant, now: MonotonicInstant
    ) {
        self.fans = fans
        self.bootSession = bootSession
        self.cameBack = Set(cameBack)
        recordedCameBack = Set(cameBack)
        self.requestedAt = requestedAt
        startedAt = now
        nextStep = now
    }

    // MARK: - Whom to write to

    /// The fans the next attempt writes to: those still out that nobody but Windlet can have forced, as far
    /// as anyone can tell. Not knowing where such a fan is does not stop the attempt.
    var toReturn: [FanID] {
        fans.filter { !isWithMacOS($0) && (!cameBack.contains($0) || askedFor.contains($0)) }
    }

    /// Fans that were seen back and are out again. Writing to them could mean fighting another app, so
    /// Windlet only watches them.
    var contested: [FanID] {
        fans.filter { cameBack.contains($0) && lastSeen[$0] != nil && !isWithMacOS($0) }
    }

    private func isWithMacOS(_ fan: FanID) -> Bool { lastSeen[fan]?.belongsToMacOS == true }

    /// A person wants the fans back, whoever has them. That is worth one more write to each contested fan.
    ///
    /// - Parameter limit: how often. An app repeats a request that was not answered, and that must not
    ///   turn into the fight this is meant to avoid.
    mutating func askAgain(atMost limit: Int) {
        guard !contested.isEmpty, timesAsked < limit else { return }
        timesAsked += 1
        askedFor.formUnion(contested)
    }

    mutating func didWrite(to fan: FanID, isAccepted: Bool) {
        if isAccepted { accepted.insert(fan) }
        askedFor.remove(fan)
        // Whatever comes of it deserves a moment.
        contestedSince = nil
    }

    /// Begins a fresh set of attempts. What is known about the fans stays.
    mutating func startOver(since event: MonotonicInstant, now: MonotonicInstant) {
        requestedAt = event
        startedAt = now
        nextStep = now
        attempts = 0
        lateAttempts = 0
        firstAttemptAt = nil
        isInContact = true
        automaticSince = nil
        contestedSince = nil
    }

    // MARK: - What the fans say

    /// Takes in a look at every fan.
    ///
    /// - Parameter modes: without the fans that could not be read.
    /// - Returns: whether this confirms the return. It takes two looks in a row, some time apart, that have
    ///   both found macOS with every single fan. Anything else in between starts the count again.
    mutating func look(
        _ modes: [FanID: FanMode], from start: MonotonicInstant, to end: MonotonicInstant, apart interval: Duration
    ) -> Bool {
        isInContact = modes.count == fans.count
        note(modes, at: end)
        guard fans.allSatisfy({ modes[$0]?.belongsToMacOS == true }) else {
            automaticSince = nil
            return false
        }
        // The firmware may change its mind in between.
        guard let since = automaticSince else {
            automaticSince = end
            return false
        }
        return start.since(since) >= interval
    }

    /// Takes in what a complete reading of the Mac says about the fans in between two looks. It can
    /// contradict them. It does not confirm anything, and a mode it lacks says nothing, because such a
    /// reading fails for many reasons.
    mutating func note(_ modes: [FanID: FanMode], at now: MonotonicInstant) {
        for fan in fans {
            guard let mode = modes[fan] else { continue }
            lastSeen[fan] = mode
            if !mode.belongsToMacOS {
                automaticSince = nil
            } else if accepted.contains(fan) {
                cameBack.insert(fan)
            }
        }
        contestedSince = contested.isEmpty ? nil : contestedSince ?? now
    }
}
