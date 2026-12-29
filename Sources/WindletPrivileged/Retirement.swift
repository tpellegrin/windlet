import Darwin
import WindletCore

/// When windletd may end because nobody needs it. launchd starts it again as soon as someone connects,
/// so ending costs nothing, while staying costs memory and keeps an old version alive.
struct Retirement {
    private let limit: Duration
    private let program: ProgramFile
    private var lastUse: MonotonicInstant

    init(after limit: Duration, program: ProgramFile, now: MonotonicInstant) {
        self.limit = limit
        self.program = program
        lastUse = now
    }

    /// - Parameters:
    ///   - isIdle: there is no session, and no fan to return. Without that nothing else counts.
    ///   - isConnected: an app or a tool is connected. That is reason enough to stay, unless an update has
    ///     replaced this program: its next connection should reach the new one.
    mutating func isDue(isIdle: Bool, isConnected: Bool, now: MonotonicInstant) -> Bool {
        if !isIdle || (isConnected && program.isInPlace) { lastUse = now }
        return now.since(lastUse) >= limit
    }
}

/// The file a process was started from. Only its place, size and date are looked at, never its content.
struct ProgramFile {
    private struct Identity: Equatable {
        let device: dev_t
        let number: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init?(path: String) {
            var status = stat()
            guard stat(path, &status) == 0 else { return nil }
            device = status.st_dev
            number = status.st_ino
            size = status.st_size
            seconds = status.st_mtimespec.tv_sec
            nanoseconds = status.st_mtimespec.tv_nsec
        }
    }

    private let path: String
    private let original: Identity?

    init(path: String) {
        self.path = path
        original = Identity(path: path)
    }

    /// False once the file has been replaced, changed or deleted.
    var isInPlace: Bool { Identity(path: path) == original }
}
