import Foundation
import os
import Testing
@testable import WindletClient
@testable import WindletCommandLine
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// `windlet record` and `windlet summary` on a simulated Mac.
@Suite struct RecordingTests {
    private final class Lines: Sendable {
        private let lines = OSAllocatedUnfairLock(initialState: [String]())
        var all: [String] { lines.withLock { $0 } }
        var file: String { all.map { $0 + "\n" }.joined() }
        func add(_ line: String) { lines.withLock { $0.append(line) } }
    }

    /// A service that must not be bothered.
    private struct CountingClient: ServiceClient {
        let requests = OSAllocatedUnfairLock(initialState: 0)

        func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply {
            requests.withLock { $0 += 1 }
            throw .unreachable
        }
    }

    private let mac = SimulatedMac()
    private let output = Lines()
    private let messages = Lines()
    private let service = CountingClient()
    private let started = Date(timeIntervalSince1970: 1_800_000_000)

    /// - Parameter duringPause: what happens to the Mac before each sample, given the seconds since the start.
    private func program(
        fanTools: [String] = [],
        files: [String: String] = [:],
        duringPause: @escaping @Sendable (SimulatedMac, Double) -> Void = { _, _ in }
    ) async -> CommandLineProgram {
        let mac = mac, started = started
        let origin = mac.elapsed
        let monitor = mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await monitor.start()
        return CommandLineProgram(environment: CommandLineProgram.Environment(
            print: output.add,
            printError: messages.add,
            monitor: {
                await monitor.tick()
                return monitor.board.report()
            },
            service: service,
            diagnose: { fatalError("not part of this") },
            pause: { pause in
                duringPause(mac, (mac.elapsed - origin).inSeconds)
                mac.advance(by: pause)
            },
            uptime: { mac.elapsed },
            date: { started + (mac.elapsed - origin).inSeconds },
            fanTools: { fanTools },
            contents: { name in
                guard let text = files[name] else { throw CocoaError(.fileReadNoSuchFile) }
                return text
            }
        ), startedAt: mac.clock.now())
    }

    private var samples: [RecordingLine.Sample] {
        output.all.compactMap { if case .sample(let sample)? = RecordingLine(text: $0) { sample } else { nil } }
    }

    /// When the samples were taken, without the milliseconds that reading takes.
    private var times: [Double] {
        samples.map { sample in
            #expect(abs(sample.elapsed - sample.elapsed.rounded()) < 0.01)
            return sample.elapsed.rounded()
        }
    }

    // MARK: - Recording

    @Test func everyLineIsARecordOfItsOwn() async throws {
        // Everything that can be missing, one after the other, and good readings in between.
        let program = await program { mac, seconds in
            mac.configure { faults in
                faults = SimulatedMac.Faults()
                switch seconds {
                case 100..<130: faults.missingSensors = ["Tp01"]
                case 160..<190: faults.missingSensors = Set(["Tg05", "Tg0D", "Tg0L", "Tg0T"])
                case 220..<250: faults.sensorOverrides = ["Tp05": .nan]
                case 280..<310: faults.isUnreachable = true
                case 340..<370: faults.answerLength = 3
                case 400..<430: faults.reportedMode = [1: 7]
                default: break
                }
            }
        }
        #expect(await program.run(["record", "--for", "10m", "--label", "a “label”\nwith a line break"]) == .success)

        for line in output.all {
            #expect(!line.contains("\n"))
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
            #expect(object is [String: Any])
            let record = try #require(RecordingLine(text: line), "\(line)")
            #expect(record.text == line, "nothing is lost on the way back")
        }
        guard case .start(let start)? = output.all.first.flatMap(RecordingLine.init),
              case .end(let end)? = output.all.last.flatMap(RecordingLine.init) else {
            Issue.record("a recording has a start and an end")
            return
        }
        #expect(start.label == "a “label”\nwith a line break")
        #expect(start.plannedSeconds == 600)
        #expect(start.requiredSensors == 14)
        #expect([start.model, start.systemBuild] == [SimulatedMac.host.model, SimulatedMac.host.systemBuild])
        #expect(start.time == started)
        #expect(times == (0...300).map { Double($0) * 2 }, "delays do not add up")
        #expect(end.samples == 301)
        #expect(end.elapsed == 600)

        let samples = samples
        func sample(at seconds: Double) throws -> RecordingLine.Sample {
            try #require(samples.first { $0.elapsed.rounded() == seconds })
        }
        #expect(try sample(at: 20).missing == [])
        #expect(try sample(at: 120).missing == ["sensors"])
        #expect(try sample(at: 120).sensors == 13)
        #expect(try sample(at: 120).hottest == nil, "the missing one may be the hottest")
        #expect(try sample(at: 120).cpu != nil)
        #expect(try sample(at: 180).missing == ["gpu", "sensors"])
        #expect(try sample(at: 240).missing == ["sensors"])
        #expect(try sample(at: 300).missing == ["cpu", "gpu", "sensors", "Fan 1", "Fan 2"])
        #expect(try sample(at: 300).inCharge == .unknown)
        #expect(try sample(at: 360).missing == ["cpu", "gpu", "sensors", "Fan 1", "Fan 2"])
        #expect(try sample(at: 420).fans.map(\.mode) == ["system", "unrecognized"])
        #expect(try sample(at: 420).inCharge == .unknown)
        #expect(try sample(at: 600).missing == [], "and all is well again")
        #expect(end.incompleteSamples == samples.count { !$0.missing.isEmpty })
        #expect(end.incompleteSamples > 60)
    }

    @Test func recordingOnlyReads() async {
        mac.setTemperatures(cpu: 99, gpu: 97)
        #expect(await program().run(["record", "--for", "30m"]) == .success)
        #expect(mac.writes.isEmpty)
        #expect(mac.load() == .none)
        #expect(service.requests.withLock { $0 } == 0, "even a connection would start the fan service")
    }

    @Test func nothingInARecordingIdentifiesItsUser() async {
        _ = await program().run(["record", "--for", "1m"])
        for secret in [NSUserName(), NSFullUserName(), NSHomeDirectory(), ProcessInfo.processInfo.hostName] where !secret.isEmpty {
            #expect(!output.file.contains(secret))
        }
    }

    @Test func aBreakLeavesAGapInsteadOfInventedSamples() async throws {
        let program = await program { mac, seconds in
            if seconds.rounded() == 20 { mac.sleep(for: .seconds(301)) }
        }
        #expect(await program.run(["record", "--for", "10m"]) == .success)
        let times = times
        #expect(times.prefix(11).last == 20)
        #expect(times[11] == 323, "the Mac woke up in the middle of an interval")
        #expect(times[12] == 324, "and the samples are back on the grid")
        #expect(times.last == 600)
        let recording = try #require(try Recording.parse(output.file).first)
        #expect(recording.concerns == ["There is a gap of 6\u{00A0}min, for example because the Mac slept."])
    }

    @Test func aMacThatCannotBeReadGetsNoRecording() async {
        mac.configure { $0.isUnreachable = true }
        #expect(await program().run(["record"]) == .failure)
        #expect(output.all.isEmpty)
        #expect(messages.file.contains("Nothing was recorded"))
    }

    @Test func otherFanToolsAreMentionedAtOnceAndInTheFile() async throws {
        #expect(await program(fanTools: ["fanhelper"]).run(["record", "--for", "1m"]) == .success)
        #expect(messages.file.contains("fanhelper"))
        let recording = try #require(try Recording.parse(output.file).first)
        #expect(recording.start.fanTools == ["fanhelper"])
        #expect(recording.concerns == ["Programs that may control fans were running: fanhelper."])
    }

    // MARK: - Summing up

    /// - Parameter readings: hottest temperature, speed of the first fan, who has the fans.
    private func file(
        label: String = "idle", planned: Double? = nil, revision: String? = "abc", isEnded: Bool = true,
        _ readings: [(Double?, Double, StatusReport.Authority)]
    ) -> String {
        let start = RecordingLine.Start(
            time: started, label: label, plannedSeconds: planned, intervalSeconds: 2, revision: revision,
            model: "MacBookPro18,2", systemVersion: "27.2", systemBuild: "26B123", fanTools: []
        )
        var lines = [RecordingLine.start(start)]
        for (index, reading) in readings.enumerated() {
            let groups = reading.0.map { [GroupReading(group: .cpu, celsius: $0, key: "Tp01"), GroupReading(group: .gpu, celsius: 40, key: "Tg05")] }
            let fan = FanState(
                id: FanID(0), limits: FanLimits(minimum: 1499, maximum: 5348)!, mode: .automatic,
                actualRPM: reading.1, targetRPM: reading.1
            )
            let report = StatusReport(
                source: .directReadOnly, phase: .system, authority: reading.2,
                message: StatusReport.Message(code: "", text: ""), host: SimulatedMac.host,
                hottest: groups?.first, groups: groups ?? [],
                coverage: SensorCoverage(usable: groups == nil ? 0 : 14, required: 14),
                fans: [StatusReport.Fan(state: fan, commandedRPM: nil, verdict: nil)], powerSource: .adapter
            )
            lines.append(.sample(RecordingLine.Sample(report, at: .seconds(index * 2), time: started, fanCount: 1)))
        }
        if isEnded {
            lines.append(.end(RecordingLine.End(
                time: started, elapsed: Double(readings.count * 2 - 2), samples: readings.count, incompleteSamples: 0, fanTools: []
            )))
        }
        return lines.map { $0.text + "\n" }.joined()
    }

    @Test func sumsUpWhatWasMeasured() async {
        let readings = (1...100).map { (Double($0) as Double?, Double($0 * 10), StatusReport.Authority.macOS) }
        let program = await program(files: ["a": file(readings.shuffled())])
        #expect(await program.run(["summary", "a"]) == .success)
        let text = output.file.replacingOccurrences(of: "\u{00A0}", with: " ")
        #expect(text.contains("Hottest  50.0 °C  95.0 °C  100.0 °C"), "\(text)")
        #expect(text.contains("Fan 1    500 RPM  950 RPM  1,000 RPM"))
        #expect(text.contains("macOS 100 %"))
        #expect(text.contains("100, all complete"))
        #expect(text.contains("Nothing speaks against using it as a baseline."))
    }

    @Test func missingReadingsAreCountedAndNotAveragedAway() throws {
        let readings: [(Double?, Double, StatusReport.Authority)] = [(50, 0, .macOS), (nil, 0, .macOS), (70, 0, .macOS)]
        let recording = try #require(try Recording.parse(file(readings)).first)
        #expect(Recording.Spread(recording.samples.compactMap(\.hottest))?.highest == 70)
        #expect(recording.concerns == ["1 of 3 samples are incomplete. Missing at times: cpu, gpu, sensors."])
        #expect(Listing.recording(recording).contains("3, 1 of them incomplete"))
    }

    @Test func someoneElseInChargeIsNoBaseline() throws {
        let readings = (0..<300).map { (60 as Double?, 0.0, $0 == 7 ? StatusReport.Authority.otherController : .macOS) }
        let recording = try #require(try Recording.parse(file(readings)).first)
        #expect(recording.concerns == ["macOS did not control the fans the whole time, as far as the fans tell."])
        #expect(Listing.recording(recording).contains("macOS 99\u{00A0}%, other app 1\u{00A0}%"), "never rounded to 100 %")
    }

    @Test func oneFileMayHoldSeveralRecordings() async {
        let readings: [(Double?, Double, StatusReport.Authority)] = [(50, 0, .macOS), (51, 0, .macOS)]
        let both = file(label: "idle", readings) + file(label: "cooldown", readings)
        let program = await program(files: ["both": both, "other": file(label: "work", revision: "def", readings)])
        #expect(await program.run(["summary", "both"]) == .success)
        #expect(output.file.contains("idle: ") && output.file.contains("cooldown: "))
        #expect(!output.file.contains("Do not compare"))
        #expect(await program.run(["summary", "both", "other"]) == .success)
        #expect(output.file.contains("Do not compare them directly"), "another revision")
    }

    @Test func aRecordingThatWasCutOffIsGoodUpToThere() throws {
        let readings = (0..<10).map { _ in (50 as Double?, 0.0, StatusReport.Authority.macOS) }
        let whole = file(planned: 600, isEnded: false, readings)
        let recording = try #require(try Recording.parse(String(whole.dropLast(40))).first)
        #expect(recording.samples.count == 9)
        #expect(recording.concerns == ["It ends after 16\u{00A0}s instead of 10\u{00A0}min."])
    }

    @Test func aDamagedFileIsNotSummedUp() async {
        let good = file([(50, 0, .macOS), (51, 0, .macOS)])
        let lines = good.split(separator: "\n")
        let files = [
            "damaged": ([lines[0], "{\"record\":\"sample\"}"] + lines[1...]).joined(separator: "\n"),
            "headless": lines[1...].joined(separator: "\n"),
            "newer": good.replacingOccurrences(of: "\"format\":1", with: "\"format\":2"),
            "pretty": "{\n  \"authority\" : \"macOS\"\n}\n",
            "empty": "",
        ]
        for name in files.keys.sorted() + ["absent"] {
            #expect(await program(files: files).run(["summary", name]) == .failure, "\(name)")
            #expect(messages.all.last?.contains(name) == true)
        }
        #expect(output.all.isEmpty)
    }

    @Test func badRequestsAreRefusedBeforeAnythingHappens() async {
        for arguments in [["record", "--for", "5"], ["record", "--for", "25h"], ["record", "file"], ["record", "--label"], ["summary"]] {
            #expect(await program().run(arguments) == .usage, "\(arguments)")
        }
        #expect(output.all.isEmpty)
    }
}
