import Foundation
import Testing
@testable import WindletCore
@testable import WindletInterface
@testable import WindletService
@testable import WindletSimulation

@MainActor
@Suite struct SettingsTests {
    private let file = FileManager.default.temporaryDirectory
        .appending(path: "windlet-tests-\(UUID().uuidString)")
        .appending(path: "settings.json")

    private var store: SettingsStore { SettingsStore(file: file) }

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    nonisolated private static let valid = """
        {"schemaVersion": 1, "adaptive": {"targetCelsius": 68, "style": "quiet", "runsOnBattery": true}, \
        "timeLimitSeconds": 7200, "showsTemperatureInMenuBar": false}
        """

    /// Everything that is not a complete, valid file of this version.
    nonisolated static let damaged = [
        "", " ", "null", "[]", "{", "{}", "\u{0}\u{0}", String(valid.dropLast(20)),
        valid.replacing("68", with: "15"), valid.replacing("68", with: "1e999"), valid.replacing("68", with: "\"68\""),
        valid.replacing("quiet", with: "silent"), valid.replacing("7200", with: "0"),
        valid.replacing("7200", with: "999999999"), valid.replacing("\"schemaVersion\": 1", with: "\"schemaVersion\": \"1\""),
        valid.replacing("\"runsOnBattery\": true", with: "\"runsOnBattery\": 1"),
        "{\"enabled\": true}", String(repeating: " ", count: 20_000) + valid,
    ]

    @Test func savedSettingsComeBack() throws {
        defer { cleanUp() }
        var settings = Settings()
        settings.policy = try AdaptivePolicy(targetCelsius: 68, style: .quiet, runsOnBattery: true)
        settings.timeLimit = 7200
        settings.showsTemperatureInMenuBar = false
        try store.save(settings)
        #expect(store.load().settings == settings)
        try write(Self.valid)
        #expect(store.load().settings == settings)
        #expect(store.load().problem == nil)
    }

    @Test func missingSettingsAreNormalAndCreateNothing() {
        let (settings, problem) = store.load()
        #expect(settings == Settings())
        #expect(problem == nil)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path(percentEncoded: false)))
    }

    @Test(arguments: damaged) func damagedSettingsAreReportedAndLeftAlone(text: String) throws {
        defer { cleanUp() }
        try write(text)
        let (settings, problem) = store.load()
        #expect(settings == Settings())
        #expect(problem == .unreadable)
        #expect(try Data(contentsOf: file) == Data(text.utf8))
    }

    @Test func settingsOfANewerVersionSurvive() throws {
        defer { cleanUp() }
        let text = #"{"schemaVersion": 2, "adaptive": {"curve": [1, 2, 3]}}"#
        try write(text)
        #expect(store.load().problem == .newerVersion)
        #expect(throws: SettingsStore.Problem.newerVersion) { try store.save(Settings()) }
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
    }

    /// There is nothing in the file that could switch Adaptive on.
    @Test func theFileDoesNotKnowWhetherAdaptiveIsOn() throws {
        defer { cleanUp() }
        try store.save(Settings(timeLimit: 3600))
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(object?.keys.sorted() == ["adaptive", "schemaVersion", "showsTemperatureInMenuBar", "timeLimitSeconds"])
        let folder = file.deletingLastPathComponent().path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["settings.json"], "no leftovers")
    }

    // MARK: - The regression: disabled configuration becomes malformed or disappears

    @Test(arguments: [nil] + damaged.map(Optional.some))
    func theAppStaysInSystemWhateverTheFileSays(text: String?) async throws {
        defer { cleanUp() }
        if let text { try write(text) }
        let rig = Rig(settings: store)
        rig.mac.setTemperatures(cpu: 98, gpu: 95)
        await rig.start()
        await rig.run(for: 40)
        #expect(rig.model.presentation.title == "System")
        #expect(rig.model.policy == .standard)
        #expect(rig.mac.writes.isEmpty)
        #expect((rig.model.notice == nil) == (text == nil))
    }

    @Test(arguments: [nil, "", valid.replacing("68", with: "nan")])
    func releaseWorksWithoutUsableSettings(text: String?) async throws {
        defer { cleanUp() }
        try store.save(Settings())
        let rig = Rig(settings: store)
        await rig.start()
        await rig.takeOver()
        #expect(rig.mac.modes == [1, 1])
        if let text { try write(text) } else { cleanUp() }
        await rig.model.returnToSystem()
        #expect(await rig.run(for: 3) { $0.report.authority == .macOS })
        #expect(rig.macOSHasFans)
    }

    @Test func aFailedSaveIsReportedAndChangesNothingElse() async throws {
        defer { cleanUp() }
        // A file where the folder should be.
        let folder = file.deletingLastPathComponent()
        try Data().write(to: folder)
        let rig = Rig(settings: store)
        await rig.start()
        await rig.takeOver()
        rig.model.setTarget(70)
        await rig.run(for: 2)
        #expect(rig.model.notice?.contains("could not be saved") == true)
        #expect(rig.model.report.session?.configuredTarget == 70)
        #expect(rig.model.report.authority == .windlet)
    }

    @Test func changesAreSavedOnQuitToo() async throws {
        defer { cleanUp() }
        let rig = Rig(settings: store)
        await rig.start()
        rig.model.setTarget(63.4)
        #expect(await rig.model.prepareToQuit())
        #expect(store.load().settings.policy.targetCelsius == 63)
    }
}
