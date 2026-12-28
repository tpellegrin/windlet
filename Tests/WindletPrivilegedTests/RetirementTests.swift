import Foundation
import Testing
@testable import WindletCore
@testable import WindletPrivileged

@Suite final class RetirementTests {
    private let folder: URL
    private let program: URL
    private let start = MonotonicInstant.seconds(100)

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("windlet-tests-\(UUID().uuidString)")
        program = folder.appendingPathComponent("windletd")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: program)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Asks every two seconds for ten minutes, as the control loop does. Returns after how many seconds
    /// it was due, or nil if it never was.
    private func due(isIdle: Bool, isConnected: Bool, from first: Int = 0, _ retirement: inout Retirement) -> Int? {
        for seconds in stride(from: 2, through: 600, by: 2) {
            let now = start + .seconds(Double(first + seconds))
            if retirement.isDue(isIdle: isIdle, isConnected: isConnected, now: now) { return seconds }
        }
        return nil
    }

    private func retirement() -> Retirement {
        Retirement(after: .seconds(30), program: ProgramFile(path: program.path), now: start)
    }

    /// The way the Finder and `ditto` to a new place do it: another file under the same name.
    private func update() throws {
        let new = folder.appendingPathComponent("new")
        try Data("new".utf8).write(to: new)
        #expect(rename(new.path, program.path) == 0)
    }

    @Test func endsHalfAMinuteAfterTheLastClient() {
        var retirement = retirement()
        #expect(due(isIdle: true, isConnected: true, &retirement) == nil)
        #expect(due(isIdle: true, isConnected: false, from: 600, &retirement) == 30)
    }

    /// The app stays open for days. It should not keep the service of the previous version alive.
    @Test func anUpdateEndsTheOldServiceAlthoughTheAppIsConnected() throws {
        var retirement = retirement()
        try update()
        #expect(due(isIdle: true, isConnected: true, &retirement) == 30)
    }

    /// Whoever has the fans returns them first, in whatever version.
    @Test(arguments: [true, false])
    func aSessionIsNeverCutShort(isUpdated: Bool) throws {
        var retirement = retirement()
        if isUpdated { try update() }
        #expect(due(isIdle: false, isConnected: true, &retirement) == nil)
        #expect(due(isIdle: false, isConnected: false, from: 600, &retirement) == nil)
    }

    @Test func everyKindOfChangeIsNoticed() throws {
        let file = ProgramFile(path: program.path)
        #expect(file.isInPlace)
        try update()
        #expect(!file.isInPlace, "replaced")

        let second = ProgramFile(path: program.path)
        try Data("changed".utf8).write(to: program, options: [])
        #expect(!second.isInPlace, "written to")

        let third = ProgramFile(path: program.path)
        try FileManager.default.removeItem(at: program)
        #expect(!third.isInPlace, "deleted")
    }

    /// Not knowing the own file is no reason to leave.
    @Test func anUnknownFileChangesNothing() {
        #expect(ProgramFile(path: folder.appendingPathComponent("nowhere").path).isInPlace)
    }
}
