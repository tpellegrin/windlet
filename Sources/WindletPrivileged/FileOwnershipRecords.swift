import Darwin
import Foundation
import WindletCore
import WindletService

/// Keeps the ownership record in a directory that only the service's own user can enter.
///
/// The record has to outlive this process, not a power failure: after a restart of the Mac it no
/// longer means anything. That is why nothing here waits for the disk.
struct FileOwnershipRecords: OwnershipRecords {
    struct Failure: Error {
        let step: String
        let code: Int32

        init(_ step: String) {
            self.step = step
            code = errno
        }
    }

    private static let file = "ownership.json"
    private static let temporaryFile = "ownership.json.new"
    private static let maximumSize = 4096

    private let directory: String
    private let owner: uid_t

    /// - Parameter owner: root in production. Tests use their own user.
    init(directory: String, owner: uid_t = 0) {
        self.directory = directory
        self.owner = owner
    }

    func load() -> StoredOwnership {
        do {
            return try withDirectory { directory in
                let descriptor = openat(directory, Self.file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else {
                    if errno == ENOENT { return .none }
                    throw Failure("open")
                }
                defer { close(descriptor) }
                return try read(descriptor).map(StoredOwnership.record) ?? .unreadable
            }
        } catch let failure as Failure where failure.step == "directory" && failure.code == ENOENT {
            return .none
        } catch {
            return .unreadable
        }
    }

    func save(_ record: OwnershipRecord) throws {
        let data = try JSONEncoder().encode(record)
        if mkdir(directory, 0o700) != 0, errno != EEXIST { throw Failure("create directory") }
        try withDirectory { directory in
            _ = unlinkat(directory, Self.temporaryFile, 0)
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
            let descriptor = openat(directory, Self.temporaryFile, flags, 0o600)
            guard descriptor >= 0 else { throw Failure("create") }
            let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            close(descriptor)
            guard written == data.count else { throw Failure("write") }
            guard renameat(directory, Self.temporaryFile, directory, Self.file) == 0 else { throw Failure("rename") }
        }
    }

    /// Removes the record and the directory around it, so an uninstalled Windlet leaves nothing.
    func clear() throws {
        do {
            try withDirectory { directory in
                _ = unlinkat(directory, Self.temporaryFile, 0)
                guard unlinkat(directory, Self.file, 0) == 0 || errno == ENOENT else { throw Failure("remove") }
            }
        } catch let failure as Failure where failure.step == "directory" && failure.code == ENOENT {
            return
        }
        _ = rmdir(directory)
    }

    /// Opens the directory once and works relative to it, so it cannot be swapped in between.
    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure("directory") }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == owner, status.st_mode & 0o077 == 0 else {
            errno = EPERM
            throw Failure("directory permissions")
        }
        return try body(descriptor)
    }

    /// Nil if the content is not a record this version understands.
    private func read(_ descriptor: Int32) throws -> OwnershipRecord? {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw Failure("inspect") }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == owner, status.st_size <= Self.maximumSize else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: Self.maximumSize)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count > 0, let record = try? JSONDecoder().decode(OwnershipRecord.self, from: Data(buffer.prefix(count))),
              record.version == 1, !record.fans.isEmpty, Set(record.fans).count == record.fans.count,
              record.fans.allSatisfy({ (0...9).contains($0.index) }),
              Set(record.returned ?? []).isSubset(of: record.fans)
        else { return nil }
        return record
    }
}
