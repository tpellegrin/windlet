import Foundation
import WindletCore

/// A note that Windlet has the fans, written before the first change and removed after the
/// confirmed return. It is what lets a restarted service clean up after a crash.
public struct OwnershipRecord: Codable, Hashable, Sendable {
    public var version = 1
    /// The boot in which the record was written. Nil if macOS did not say.
    public var bootSession: String?
    public var fans: [FanID]
    /// Those of them that macOS has had again since, after a return that the firmware accepted. If one of
    /// them is forced now, that may be somebody else's doing. Nil if none is known, as in every record of
    /// an earlier version. Those versions ignore this field.
    public var returned: [FanID]?

    public init(bootSession: String?, fans: [FanID], returned: [FanID]? = nil) {
        self.bootSession = bootSession
        self.fans = fans
        self.returned = returned
    }

    /// True only if the Mac has certainly been restarted since. The fans then start in automatic mode,
    /// and whoever changed them afterwards was not Windlet.
    ///
    /// It takes two known boots to tell. Without one of them the record may well be from this boot.
    func isFromEarlierBoot(than current: String?) -> Bool {
        guard let recorded = Self.known(bootSession), let current = Self.known(current) else { return false }
        return recorded != current
    }

    /// Earlier versions wrote these words when they did not know the boot.
    private static func known(_ bootSession: String?) -> String? {
        bootSession.flatMap { ["", "unknown"].contains($0) ? nil : $0 }
    }
}

public enum StoredOwnership: Hashable, Sendable {
    case none
    case record(OwnershipRecord)
    /// Something is there but cannot be understood. Treated as "Windlet may have had the fans".
    case unreadable
}

public protocol OwnershipRecords: Sendable {
    func load() -> StoredOwnership
    func save(_ record: OwnershipRecord) throws
    func clear() throws
}

/// For processes without a writer. They cannot take over fans, so they have nothing to record.
public struct NoOwnershipRecords: OwnershipRecords {
    struct NotSupported: Error {}

    public init() {}
    public func load() -> StoredOwnership { .none }
    public func save(_ record: OwnershipRecord) throws { throw NotSupported() }
    public func clear() throws {}
}
