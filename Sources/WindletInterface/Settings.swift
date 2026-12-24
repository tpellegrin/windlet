import Foundation
import WindletCore

/// What the app remembers between launches.
///
/// Whether Adaptive is on is deliberately not among it. Every launch starts with macOS in charge,
/// and no damage to this file can start fan control or get in the way of ending it.
struct Settings: Hashable, Sendable {
    var policy = AdaptivePolicy.standard
    /// How long a new session may last, in seconds. Nil means until it is ended.
    var timeLimit: Double?
    var showsTemperatureInMenuBar = true

    static let timeLimits: [Double] = [30 * 60, 3600, 2 * 3600, 4 * 3600, 8 * 3600]
}

/// Reads and writes the settings file of the current user. The fan service never sees it.
struct SettingsStore {
    enum Problem: Error, Hashable {
        case unreadable
        /// Written by a newer version. Left alone, so that going back to that version loses nothing.
        case newerVersion
        case notSaved

        var summary: String {
            switch self {
            case .unreadable: "The settings file is damaged, so the standard settings apply."
            case .newerVersion:
                "The settings come from a newer version of Windlet. Standard settings apply and changes are not saved."
            case .notSaved: "The settings could not be saved."
            }
        }
    }

    static let currentVersion = 1
    private static let maximumBytes = 16 * 1024

    /// Nil keeps everything in memory, as the simulation does.
    let file: URL?

    static func standard(identifier: String) -> SettingsStore {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return SettingsStore(file: folder?.appending(path: identifier).appending(path: "settings.json"))
    }

    private struct Stored: Codable {
        var schemaVersion: Int
        var adaptive: AdaptivePolicy
        var timeLimitSeconds: Double?
        var showsTemperatureInMenuBar: Bool
    }

    private struct Envelope: Decodable {
        var schemaVersion: Int
    }

    /// Reading never creates or repairs anything.
    func load() -> (settings: Settings, problem: Problem?) {
        guard let file, FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            return (Settings(), nil)
        }
        guard let data = try? Data(contentsOf: file), data.count <= Self.maximumBytes,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        else { return (Settings(), .unreadable) }
        guard envelope.schemaVersion <= Self.currentVersion else { return (Settings(), .newerVersion) }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return (Settings(), .unreadable) }

        var settings = Settings(
            policy: stored.adaptive,
            showsTemperatureInMenuBar: stored.showsTemperatureInMenuBar
        )
        if let limit = stored.timeLimitSeconds {
            // Only the choices the app offers. An unknown limit must not turn into "no limit".
            guard Settings.timeLimits.contains(limit) else { return (Settings(), .unreadable) }
            settings.timeLimit = limit
        }
        return (settings, nil)
    }

    /// Replaces the file in one step, so an interrupted write leaves the old one intact.
    func save(_ settings: Settings) throws(Problem) {
        guard let file else { return }
        if load().problem == .newerVersion { throw .newerVersion }
        let stored = Stored(
            schemaVersion: Self.currentVersion,
            adaptive: settings.policy,
            timeLimitSeconds: settings.timeLimit,
            showsTemperatureInMenuBar: settings.showsTemperatureInMenuBar
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(stored).write(to: file, options: .atomic)
        } catch {
            throw .notSaved
        }
    }
}
