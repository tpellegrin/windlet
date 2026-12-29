import Foundation
import WindletCore

/// Permission to take over the fans, held by one connection of the app.
struct Session {
    struct Expiry: Equatable {
        let reason: ReleaseReason
        let since: MonotonicInstant
    }

    let id: UUID
    let owner: Peer
    let startedAt: MonotonicInstant
    var policy: AdaptivePolicy
    /// Nil if the session has no time limit.
    var endsAt: MonotonicInstant?
    /// The app has to renew before this moment.
    var leaseEndsAt: MonotonicInstant
    var lastSequence: UInt64 = 0
    /// False after a wake, until the app has reported back. Until then macOS keeps the fans.
    var isOwnerPresent = true

    /// Why this session may no longer do anything, or nil while it may.
    ///
    /// The only rule about time. It is asked at every deadline, for every message of the app and
    /// right before every single write that takes or steers a fan. Returning the fans never asks.
    func expiry(at now: MonotonicInstant) -> Expiry? {
        var expiries = [Expiry(reason: .leaseExpired, since: leaseEndsAt)]
        if let endsAt { expiries.append(Expiry(reason: .timeLimit, since: endsAt)) }
        // Whatever ran out first is the reason.
        return expiries.filter { now >= $0.since }.min { $0.since < $1.since }
    }
}
