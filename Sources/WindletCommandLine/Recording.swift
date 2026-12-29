import Foundation
import WindletCore

/// What `windlet record` writes: one JSON object per line. Every line can be read on its own, so a
/// recording that was cut off is still good up to there.
///
/// It holds readings and what is needed to compare them, and nothing that identifies the Mac or its user.
enum RecordingLine: Hashable, Sendable {
    case start(Start)
    case sample(Sample)
    case end(End)

    /// Raised when a line changes its meaning, not when it gains a field.
    static let currentFormat = 1

    struct Start: Codable, Hashable, Sendable {
        var format = RecordingLine.currentFormat
        var time: Date
        var label: String?
        /// Absent if the recording goes on until someone stops it.
        var plannedSeconds: Double?
        var intervalSeconds: Double
        var version = WindletVersion.current
        /// The code this program was built from. Absent if it was not packaged.
        var revision: String?
        var profile = BuildProfile.current
        var model: String
        var systemVersion: String
        var systemBuild: String
        var firmware: String?
        /// Absent if Windlet does not know the sensors of this model.
        var requiredSensors: Int?
        /// Running programs whose name suggests that they control fans.
        var fanTools: [String]
    }

    struct Sample: Codable, Hashable, Sendable {
        struct Fan: Codable, Hashable, Sendable {
            var name: String
            var rpm: Double
            var target: Double
            var mode: String
        }

        var time: Date
        /// Seconds since the start, including any time the Mac slept.
        var elapsed: Double
        /// The hottest sensor of each group in °C, as far as they could be read.
        var cpu: Double?
        var gpu: Double?
        /// Absent unless every required sensor could be read: the missing one may be the hottest.
        var hottest: Double?
        /// How many of the required sensors could be read.
        var sensors: Int
        var fans: [Fan]
        var pressure: ThermalPressure
        var power: PowerSource
        /// Judged from the fans alone. A session of Windlet looks like any other controller here.
        var inCharge: StatusReport.Authority
        /// What could not be read. Empty if nothing is missing.
        var missing: [String]

        init(_ report: StatusReport, at elapsed: Duration, time: Date, fanCount: Int) {
            func tenths(_ value: Double) -> Double { (value * 10).rounded() / 10 }
            self.time = time
            self.elapsed = (elapsed.inSeconds * 1000).rounded() / 1000
            cpu = report.groups.first { $0.group == .cpu }.map { tenths($0.celsius) }
            gpu = report.groups.first { $0.group == .gpu }.map { tenths($0.celsius) }
            hottest = report.hottest.map { tenths($0.celsius) }
            sensors = report.coverage?.usable ?? 0
            fans = report.fans.map { Fan(name: $0.name, rpm: $0.actualRPM, target: $0.targetRPM, mode: $0.mode) }
            pressure = report.thermalPressure
            power = report.powerSource
            inCharge = report.authority

            missing = []
            if cpu == nil { missing.append("cpu") }
            if gpu == nil { missing.append("gpu") }
            if report.coverage?.isComplete != true { missing.append("sensors") }
            for index in 0..<fanCount where !report.fans.contains(where: { $0.index == index }) {
                missing.append(FanID(index).description)
            }
        }
    }

    struct End: Codable, Hashable, Sendable {
        var time: Date
        var elapsed: Double
        var samples: Int
        var incompleteSamples: Int
        var fanTools: [String]
    }

    /// Without line breaks, whatever the label contains.
    var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    init?(text: some StringProtocol) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let line = try? decoder.decode(RecordingLine.self, from: Data(text.utf8)) else { return nil }
        self = line
    }
}

extension RecordingLine: Codable {
    private enum Kind: String, Codable { case start, sample, end }
    private enum Key: String, CodingKey { case record }

    init(from decoder: any Decoder) throws {
        switch try decoder.container(keyedBy: Key.self).decode(Kind.self, forKey: .record) {
        case .start: self = .start(try Start(from: decoder))
        case .sample: self = .sample(try Sample(from: decoder))
        case .end: self = .end(try End(from: decoder))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .start(let start):
            try container.encode(Kind.start, forKey: .record)
            try start.encode(to: encoder)
        case .sample(let sample):
            try container.encode(Kind.sample, forKey: .record)
            try sample.encode(to: encoder)
        case .end(let end):
            try container.encode(Kind.end, forKey: .record)
            try end.encode(to: encoder)
        }
    }
}

/// A recording read back, for `windlet summary`.
struct Recording: Sendable {
    struct Damage: Error, Equatable {
        let message: String

        init(_ message: String) {
            self.message = message
        }
    }

    /// Median, 95th percentile and maximum, each of them a value that was really measured.
    struct Spread: Equatable, Sendable {
        let median: Double
        let high: Double
        let highest: Double

        init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            func rank(_ share: Double) -> Double { sorted[max(0, Int((share * Double(sorted.count)).rounded(.up)) - 1)] }
            median = rank(0.5)
            high = rank(0.95)
            highest = sorted[sorted.count - 1]
        }
    }

    var start: RecordingLine.Start
    var samples: [RecordingLine.Sample] = []
    /// Absent if the recording was stopped or cut off.
    var end: RecordingLine.End?

    /// Reads all recordings in a file. Only its very last line may be incomplete.
    static func parse(_ text: String) throws(Damage) -> [Recording] {
        var recordings: [Recording] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() where !line.isEmpty {
            guard let content = RecordingLine(text: line) else {
                if index == lines.count - 1, !recordings.isEmpty { break }
                throw Damage("Line \(index + 1) does not belong to a recording.")
            }
            if case .start(let start) = content {
                guard start.format <= RecordingLine.currentFormat else {
                    throw Damage("Line \(index + 1) comes from a newer version of Windlet.")
                }
                recordings.append(Recording(start: start))
                continue
            }
            guard let current = recordings.indices.last, recordings[current].end == nil else {
                throw Damage("Line \(index + 1) comes without the start of a recording.")
            }
            switch content {
            case .start: break
            case .sample(let sample): recordings[current].samples.append(sample)
            case .end(let end): recordings[current].end = end
            }
        }
        guard !recordings.isEmpty else { throw Damage("There is no recording in it.") }
        return recordings
    }

    var seconds: Double { end?.elapsed ?? samples.last?.elapsed ?? 0 }
    var incompleteSamples: Int { samples.count { !$0.missing.isEmpty } }
    var fanNames: [String] { Set(samples.flatMap { $0.fans.map(\.name) }).sorted() }

    /// Readings can be compared directly only if these agree.
    var origin: [String?] { [start.version, start.revision, start.profile.rawValue, start.model, start.systemBuild] }

    /// What speaks against using this as a baseline of the Mac under macOS alone.
    var concerns: [String] {
        var concerns: [String] = []
        if let planned = start.plannedSeconds, end == nil {
            concerns.append(
                "It ends after \(Duration.seconds(seconds).shortText) instead of \(Duration.seconds(planned).shortText)."
            )
        }
        if samples.isEmpty { return concerns + ["It has no samples."] }
        if incompleteSamples > 0 {
            let missing = Set(samples.flatMap(\.missing)).sorted().joined(separator: ", ")
            concerns.append("\(incompleteSamples) of \(samples.count) samples are incomplete. Missing at times: \(missing).")
        }
        let longestGap = zip(samples, samples.dropFirst()).map { $1.elapsed - $0.elapsed }.max() ?? 0
        if longestGap > 3 * start.intervalSeconds {
            concerns.append("There is a gap of \(Duration.seconds(longestGap).shortText), for example because the Mac slept.")
        }
        let tools = Set(start.fanTools + (end?.fanTools ?? [])).sorted()
        if !tools.isEmpty {
            concerns.append("Programs that may control fans were running: \(tools.joined(separator: ", ")).")
        }
        if samples.contains(where: { $0.inCharge != .macOS }) {
            concerns.append("macOS did not control the fans the whole time, as far as the fans tell.")
        }
        if Set(samples.map(\.power)).count > 1 { concerns.append("The power source changed.") }
        return concerns
    }
}
