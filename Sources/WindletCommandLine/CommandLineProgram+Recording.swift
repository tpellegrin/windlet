import Foundation
import WindletClient
import WindletCore

extension CommandLineProgram {
    static let recordingInterval: Duration = .seconds(2)

    /// Writes readings until the time is over or someone stops it.
    ///
    /// It reads the fans itself and never talks to the fan service: connecting alone would start it.
    func record(label: String?, seconds: Double?) async -> ExitCode {
        let interval = Self.recordingInterval
        var report = await environment.monitor()
        // Trouble later on belongs in the recording. A Mac that cannot be read at all does not need one.
        guard report.phase != .unavailable else {
            return refuse(["Nothing was recorded.", report.message.text], as: .failure)
        }
        let profile = ModelProfile.known(for: report.host.model)
        let fanCount = profile?.fanCount ?? report.fans.count
        let tools = environment.fanTools()
        environment.print(RecordingLine.start(RecordingLine.Start(
            time: environment.date(),
            label: label,
            plannedSeconds: seconds,
            intervalSeconds: interval.inSeconds,
            revision: BuildRevision.current(),
            model: report.host.model,
            systemVersion: report.host.systemVersion,
            systemBuild: report.host.systemBuild,
            firmware: report.host.firmware,
            requiredSensors: profile?.requiredSensors.count,
            fanTools: tools
        )).text)
        let length = seconds.map { "for " + Duration.seconds($0).shortText } ?? "until you press Control-C"
        environment.printError("Recording \(length). This only reads.")
        if !tools.isEmpty {
            environment.printError(
                "Running programs that may control fans: \(tools.joined(separator: ", ")). Quit them first for a baseline."
            )
        }

        let start = environment.uptime()
        var elapsed: Duration = .zero
        var count = 0, incomplete = 0
        while true {
            let sample = RecordingLine.Sample(report, at: elapsed, time: environment.date(), fanCount: fanCount)
            environment.print(RecordingLine.sample(sample).text)
            count += 1
            if !sample.missing.isEmpty { incomplete += 1 }
            if count % 30 == 0 { environment.printError(Self.progress(sample)) }

            // Always a multiple of the interval, so delays do not add up. After a longer break, such as
            // sleep, it goes on from there. The samples in between do not exist.
            let now = (environment.uptime() - start).inSeconds
            let next = ((now / interval.inSeconds).rounded(.down) + 1) * interval.inSeconds
            if let seconds, next > seconds { break }
            await environment.pause(.seconds(next - now))
            report = await environment.monitor()
            elapsed = environment.uptime() - start
        }
        environment.print(RecordingLine.end(RecordingLine.End(
            time: environment.date(),
            elapsed: elapsed.inSeconds.rounded(),
            samples: count,
            incompleteSamples: incomplete,
            fanTools: environment.fanTools()
        )).text)
        environment.printError("Done: \(count) samples, \(incomplete) of them incomplete.")
        return incomplete < count ? .success : .failure
    }

    private static func progress(_ sample: RecordingLine.Sample) -> String {
        let temperature = sample.hottest.map { "hottest \($0.degreesText)" } ?? "readings incomplete"
        let fans = sample.fans.map { "\($0.name) \($0.rpm.rpmText)" }
        return "\(Duration.seconds(sample.elapsed).shortText): " + ([temperature] + fans).joined(separator: ", ")
    }

    func summarize(_ files: [String]) -> ExitCode {
        var recordings: [Recording] = []
        for file in files {
            do {
                recordings += try Recording.parse(try environment.contents(file))
            } catch let damage as Recording.Damage {
                return refuse(["\(file) cannot be summed up.", damage.message], as: .failure)
            } catch {
                return refuse(["\(file) could not be read."], as: .failure)
            }
        }
        environment.print(recordings.map(Listing.recording).joined(separator: "\n\n"))
        if Set(recordings.map(\.origin)).count > 1 {
            environment.print("\nThese recordings come from different builds or Macs. Do not compare them directly.")
        }
        return .success
    }
}
