import Foundation
import Testing
@testable import WindletCore
@testable import WindletPrivileged
@testable import WindletService

/// Uses a temporary directory and the current user in place of /var/db and root.
@Suite final class FileOwnershipRecordsTests {
    private let base: String
    private let directory: String
    private let records: FileOwnershipRecords
    private let record = OwnershipRecord(bootSession: "boot", fans: [FanID(0), FanID(1)])

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("windlet-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        base = url.path
        directory = base + "/service"
        records = FileOwnershipRecords(directory: directory, owner: geteuid())
    }

    deinit {
        try? FileManager.default.removeItem(atPath: base)
    }

    private var file: String { directory + "/ownership.json" }

    private func permissions(_ path: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    @Test func remembersReplacesAndForgets() throws {
        #expect(records.load() == .none)
        try records.save(record)
        #expect(records.load() == .record(record))
        let newer = OwnershipRecord(bootSession: "later", fans: [FanID(1)])
        try records.save(newer)
        #expect(records.load() == .record(newer))
        try records.clear()
        #expect(records.load() == .none)
        #expect(!FileManager.default.fileExists(atPath: directory), "nothing is left behind")
        try records.clear()
    }

    @Test func remembersWhichFansCameBack() throws {
        try records.save(record)
        let known = OwnershipRecord(bootSession: "boot", fans: record.fans, returned: [FanID(1)])
        try records.save(known)
        #expect(records.load() == .record(known))
    }

    /// Records from before there was anything to say about that. They mean both fans, as they always did.
    @Test func recordsOfEarlierVersionsStillCount() throws {
        try records.save(record)
        let written = try String(contentsOfFile: file, encoding: .utf8)
        #expect(!written.contains("returned"), "and an earlier version finds what it expects")
        let earlier = #"{"version":1,"bootSession":"boot","fans":[{"index":0},{"index":1}]}"#
        try Data(earlier.utf8).write(to: URL(fileURLWithPath: file))
        #expect(records.load() == .record(record))
        #expect(record.returned == nil)
    }

    /// An earlier version meets a record of this one. It has to understand the part that it knows.
    @Test func earlierVersionsCanReadTheRecord() throws {
        struct Earlier: Decodable {
            var version: Int
            var bootSession: String?
            var fans: [FanID]
        }
        try records.save(OwnershipRecord(bootSession: "boot", fans: record.fans, returned: [FanID(0)]))
        let earlier = try JSONDecoder().decode(Earlier.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        #expect(earlier.version == 1)
        #expect(earlier.bootSession == "boot")
        #expect(earlier.fans == record.fans)
    }

    /// The new record cannot be written completely, or cannot take the place of the old one.
    @Test func aFailedUpdateKeepsTheOldRecord() throws {
        try records.save(record)
        // Something that cannot be removed like a file is in the way of the new one.
        try FileManager.default.createDirectory(atPath: file + ".new/full", withIntermediateDirectories: true)
        let known = OwnershipRecord(bootSession: "boot", fans: record.fans, returned: record.fans)
        #expect(throws: (any Error).self) { try records.save(known) }
        #expect(records.load() == .record(record))
        try FileManager.default.removeItem(atPath: file + ".new")
        try records.save(known)
        #expect(records.load() == .record(known))
    }

    @Test func onlyTheOwnerCanReadIt() throws {
        try records.save(record)
        #expect(try permissions(directory) == 0o700)
        #expect(try permissions(file) == 0o600)
    }

    @Test(arguments: [
        "", "{", "null", "{\"version\":2,\"bootSession\":\"boot\",\"fans\":[{\"index\":0}]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[{\"index\":12}]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[{\"index\":-1}]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[{\"index\":0},{\"index\":0}]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[{\"index\":0}],\"returned\":[{\"index\":1}]}",
        "{\"version\":1,\"bootSession\":\"boot\",\"fans\":[{\"index\":0}],\"returned\":\"all\"}",
    ])
    func damagedRecordsAreNeitherTrustedNorIgnored(content: String) throws {
        try records.save(record)
        try Data(content.utf8).write(to: URL(fileURLWithPath: file))
        #expect(records.load() == .unreadable)
    }

    @Test func oversizedRecordsAreRefused() throws {
        try records.save(record)
        let padding = String(repeating: " ", count: 5000)
        try Data((#"{"version":1,"bootSession":"boot","fans":[{"index":0}]}"# + padding).utf8)
            .write(to: URL(fileURLWithPath: file))
        #expect(records.load() == .unreadable)
    }

    @Test func aLinkInPlaceOfTheFileIsNotFollowed() throws {
        let victim = base + "/victim"
        try Data("precious".utf8).write(to: URL(fileURLWithPath: victim))
        try records.save(record)
        try FileManager.default.removeItem(atPath: file)
        try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: victim)
        #expect(records.load() == .unreadable)
        try records.save(record)
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "precious")
        #expect(records.load() == .record(record))
    }

    @Test func aLinkInPlaceOfTheTemporaryFileIsNotFollowed() throws {
        let victim = base + "/victim"
        try Data("precious".utf8).write(to: URL(fileURLWithPath: victim))
        try records.save(record)
        try FileManager.default.createSymbolicLink(atPath: file + ".new", withDestinationPath: victim)
        try records.save(record)
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "precious")
    }

    @Test func aLinkInPlaceOfTheDirectoryIsRefused() throws {
        let elsewhere = base + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory, withDestinationPath: elsewhere)
        #expect(records.load() == .unreadable)
        #expect(throws: (any Error).self) { try records.save(record) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    @Test func aDirectoryOthersCouldChangeIsRefused() throws {
        try records.save(record)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory)
        #expect(records.load() == .unreadable)
        #expect(throws: (any Error).self) { try records.save(record) }
    }

    @Test func aDirectoryOfSomeoneElseIsRefused() throws {
        try records.save(record)
        let other = FileOwnershipRecords(directory: directory, owner: geteuid() + 1)
        #expect(other.load() == .unreadable)
        #expect(throws: (any Error).self) { try other.save(record) }
    }

    @Test func anImpossibleLocationFailsInsteadOfPretending() {
        let nowhere = FileOwnershipRecords(directory: base + "/missing/deeper", owner: geteuid())
        #expect(nowhere.load() == .none)
        #expect(throws: (any Error).self) { try nowhere.save(record) }
    }
}
