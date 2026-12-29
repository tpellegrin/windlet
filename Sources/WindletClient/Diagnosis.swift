import WindletCore
import WindletHardware
import WindletService
import WindletXPC

/// A read-only examination of this Mac and this build, for `windlet doctor` and bug reports.
public struct Diagnosis: Codable, Sendable {
    public enum Level: String, Codable, Sendable {
        case ok, note, problem
    }

    public struct Finding: Codable, Hashable, Sendable {
        public var subject: String
        public var level: Level
        public var text: String

        public init(_ subject: String, _ level: Level, _ text: String) {
            self.subject = subject
            self.level = level
            self.text = text
        }
    }

    /// Everything a diagnosis is based on, so that tests can supply it.
    public struct Evidence: Sendable {
        public var host: HostIdentity
        public var build: BuildProfile
        public var revision: String?
        public var identity: CodeIdentity?
        public var isLegacyControllerRunning: Bool
        public var possibleFanTools: [String]
        /// Nil when this build has no service to ask.
        public var service: Result<StatusReport, ServiceConnectionFailure>?
        /// Two reports from this process, about a second apart.
        public var first: StatusReport
        public var second: StatusReport

        public init(
            host: HostIdentity,
            build: BuildProfile,
            revision: String? = nil,
            identity: CodeIdentity?,
            isLegacyControllerRunning: Bool,
            possibleFanTools: [String],
            service: Result<StatusReport, ServiceConnectionFailure>?,
            first: StatusReport,
            second: StatusReport
        ) {
            self.host = host
            self.build = build
            self.revision = revision
            self.identity = identity
            self.isLegacyControllerRunning = isLegacyControllerRunning
            self.possibleFanTools = possibleFanTools
            self.service = service
            self.first = first
            self.second = second
        }
    }

    public var version = WindletVersion.current
    public var findings: [Finding]

    public var hasProblems: Bool { findings.contains { $0.level == .problem } }

    /// Reads this Mac twice. Changes nothing.
    public static func examine(connection: XPCServiceClient?) async -> Diagnosis {
        let monitor = ReadOnlyMonitor()
        let first = await monitor.read()
        try? await Task.sleep(for: .seconds(1))
        let second = await monitor.read()

        var service: Result<StatusReport, ServiceConnectionFailure>?
        if let connection {
            do {
                service = switch try await connection.send(.status) {
                case .status(let report, _): .success(report)
                case .rejected(let rejection): .failure(.refused(rejection))
                default: .failure(.invalidReply)
                }
            } catch {
                service = .failure(error)
            }
        }
        return Diagnosis(Evidence(
            host: SystemHost.identity(),
            build: .current,
            revision: BuildRevision.current(),
            identity: .current(),
            isLegacyControllerRunning: SystemHost().isLegacyControllerRunning(),
            possibleFanTools: ReadOnlyMonitor.possibleFanTools(),
            service: service,
            first: first,
            second: second
        ))
    }

    public init(_ evidence: Evidence) {
        findings = [
            Self.build(evidence),
            Self.signature(evidence),
            Self.mac(evidence),
            Self.fans(evidence),
            Self.sensors(evidence),
            Self.authority(evidence),
            Self.otherTools(evidence),
            Self.service(evidence),
            Self.control(evidence),
        ]
    }

    private static func build(_ evidence: Evidence) -> Finding {
        let revision = evidence.revision.map { ", revision \($0)" } ?? ""
        return Finding("Build", .ok, "Windlet \(WindletVersion.current), \(evidence.build.title)" + revision)
    }

    private static func signature(_ evidence: Evidence) -> Finding {
        guard let team = evidence.identity?.team else {
            return Finding("Signature", .note, "No developer team, so there is no fan service to talk to")
        }
        return Finding("Signature", .ok, "Signed by team \(team)")
    }

    private static func mac(_ evidence: Evidence) -> Finding {
        let host = evidence.host
        let text = "\(host.model), macOS \(host.systemVersion) (\(host.systemBuild))"
        guard let profile = ModelProfile.known(for: host.model) else {
            return Finding("Mac", .note, text + ". Windlet knows no sensors for this model")
        }
        return Finding("Mac", .ok, "\(profile.marketingName), " + text)
    }

    private static func fans(_ evidence: Evidence) -> Finding {
        let fans = evidence.second.fans
        guard !fans.isEmpty else {
            return Finding("Fans", .problem, "Could not be read. \(evidence.second.message.text)")
        }
        let ranges = fans.map { "\($0.name) from \($0.minimumRPM.rpmText) to \($0.maximumRPM.rpmText)" }
        return Finding("Fans", .ok, ranges.joined(separator: ", "))
    }

    private static func sensors(_ evidence: Evidence) -> Finding {
        guard ModelProfile.known(for: evidence.host.model) != nil else {
            return Finding("Sensors", .note, "Not read, because their meaning on this model is unknown")
        }
        let groups = evidence.second.groups
        guard let coverage = evidence.second.coverage else {
            return Finding("Sensors", .problem, "Could not be read. \(evidence.second.message.text)")
        }
        let text = groups.map { "\($0.group.title) \($0.celsius.degreesText)" }.joined(separator: ", ")
        guard coverage.isComplete, groups.count == SensorGroup.allCases.count else {
            let rest = text.isEmpty ? "" : " The others read \(text), but the hottest may be missing."
            let lost = SensorGroup.allCases.filter { group in !groups.contains { $0.group == group } }
                .map { " " + TelemetryProblem.lostGroup($0).summary }.joined()
            return Finding("Sensors", .problem, "Only \(coverage.summary) can be read." + rest + lost)
        }
        guard groups != evidence.first.groups else {
            return Finding("Sensors", .note, "\(coverage.summary), \(text). Neither value changed within a second")
        }
        return Finding("Sensors", .ok, "\(coverage.summary), \(text), changing as expected")
    }

    private static func authority(_ evidence: Evidence) -> Finding {
        var report = evidence.second
        // This process cannot tell its own service's work from anyone else's. The service can, or knows
        // that nobody can.
        if report.authority == .otherController, case .success(let service)? = evidence.service,
           [.windlet, .returning, .unconfirmed].contains(service.authority) {
            report = service
        }
        return switch report.authority {
        case .macOS, .windlet: Finding("Fan control", .ok, report.authorityText)
        case .returning, .otherController: Finding("Fan control", .note, report.authorityText)
        case .unknown: Finding("Fan control", .problem, report.authorityText)
        case .unconfirmed: Finding("Fan control", .problem, "\(report.authorityText) \(report.returnAdvice)")
        }
    }

    private static func otherTools(_ evidence: Evidence) -> Finding {
        if evidence.isLegacyControllerRunning {
            return Finding("Other tools", .problem, ControlBlocker.legacyController.summary)
        }
        guard !evidence.possibleFanTools.isEmpty else {
            return Finding("Other tools", .ok, "No running program looks like a fan tool")
        }
        let names = evidence.possibleFanTools.joined(separator: ", ")
        return Finding("Other tools", .note, "Running programs that may control fans, judged by name: \(names)")
    }

    private static func service(_ evidence: Evidence) -> Finding {
        switch evidence.service {
        case nil: Finding("Fan service", .note, "Not used by this build")
        case .success(let report)?: Finding("Fan service", .ok, "Running. \(report.stateTitle)")
        case .failure(let failure)?: Finding("Fan service", failure == .unreachable ? .note : .problem, failure.summary)
        }
    }

    private static func control(_ evidence: Evidence) -> Finding {
        let report = if case .success(let report)? = evidence.service { report } else { evidence.second }
        guard let blocker = report.controlBlockers.first else {
            return Finding("Adaptive", .ok, "Available")
        }
        return Finding("Adaptive", .note, "Not available. \(blocker.text)")
    }
}
