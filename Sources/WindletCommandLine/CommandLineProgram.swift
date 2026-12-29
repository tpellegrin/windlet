import Foundation
import WindletClient
import WindletCore
import WindletService
import WindletSimulation
import WindletXPC

/// Exit codes are part of the interface. They are listed in the help text and in the README.
public enum ExitCode: Int32, Sendable {
    case success = 0
    /// The hardware could not be read, or `doctor` found a problem.
    case failure = 1
    case usage = 2
    /// Fan control does not exist in this build or on this Mac.
    case notAvailable = 3
    /// The app or the fan service refused, or did not do what was asked.
    case notDone = 4
    /// It is not confirmed that Adaptive has ended and that macOS has the fans.
    case notWithSystem = 5
}

public struct CommandLineProgram: Sendable {
    /// Everything outside the program itself, so that tests can replace it.
    public struct Environment: Sendable {
        public var print: @Sendable (String) -> Void
        public var printError: @Sendable (String) -> Void
        /// Reads this Mac without being able to change it. The same monitor every time, because it
        /// notices some problems only by comparing readings.
        public var monitor: @Sendable () async -> StatusReport
        /// The connection to the fan service, if this build can have one.
        public var service: (any ServiceClient)?
        public var diagnose: @Sendable () async -> Diagnosis
        public var pause: @Sendable (Duration) async -> Void
        /// Time since some moment in the past, including the time the Mac slept.
        public var uptime: @Sendable () -> Duration
        public var date: @Sendable () -> Date
        /// Running programs whose name suggests that they control fans.
        public var fanTools: @Sendable () -> [String]
        /// The text of a file.
        public var contents: @Sendable (String) throws -> String

        public init(
            print: @escaping @Sendable (String) -> Void,
            printError: @escaping @Sendable (String) -> Void,
            monitor: @escaping @Sendable () async -> StatusReport,
            service: (any ServiceClient)?,
            diagnose: @escaping @Sendable () async -> Diagnosis,
            pause: @escaping @Sendable (Duration) async -> Void,
            uptime: @escaping @Sendable () -> Duration,
            date: @escaping @Sendable () -> Date = { Date() },
            fanTools: @escaping @Sendable () -> [String] = { [] },
            contents: @escaping @Sendable (String) throws -> String = {
                try String(contentsOfFile: $0, encoding: .utf8)
            }
        ) {
            self.print = print
            self.printError = printError
            self.monitor = monitor
            self.service = service
            self.diagnose = diagnose
            self.pause = pause
            self.uptime = uptime
            self.date = date
            self.fanTools = fanTools
            self.contents = contents
        }

        public static func standard() -> Environment {
            let connection = XPCServiceClient.forThisProgram(.commandLine)
            let monitor = ReadOnlyMonitor()
            let origin = ContinuousClock.now
            return Environment(
                print: {
                    Swift.print($0)
                    // In a file nothing may wait for the next line: someone may stop the program before.
                    fflush(nil)
                },
                printError: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                monitor: { await monitor.read() },
                service: connection,
                diagnose: { await Diagnosis.examine(connection: connection) },
                pause: { try? await Task.sleep(for: $0) },
                uptime: { origin.duration(to: .now) },
                fanTools: { ReadOnlyMonitor.possibleFanTools() }
            )
        }
    }

    let environment: Environment
    /// When the person gave the command, on the clock that the fan service uses as well.
    let startedAt: MonotonicInstant

    /// - Parameter startedAt: taken before anything that could make this program wait.
    public init(environment: Environment, startedAt: MonotonicInstant) {
        self.environment = environment
        self.startedAt = startedAt
    }

    public func run(_ arguments: [String]) async -> ExitCode {
        let invocation: Invocation
        do {
            invocation = try Invocation(arguments)
        } catch {
            environment.printError("\(error.message)\nRun “windlet help” to see what is possible.")
            return .usage
        }
        switch invocation {
        case .help:
            environment.print(Self.help)
            return .success
        case .version:
            environment.print("windlet \(WindletVersion.current)")
            return .success
        case .status(let json):
            return await status(json: json)
        case .doctor(let json):
            return await doctor(json: json)
        case .listScenarios:
            environment.print(Listing.scenarios())
            return .success
        case .simulate(let name, let seed, let json):
            return await simulate(name, seed: seed, json: json)
        case .adaptive(let policy, let timeLimit):
            return await adaptive(policy, timeLimit: timeLimit)
        case .system:
            return await system()
        case .record(let label, let seconds):
            return await record(label: label, seconds: seconds)
        case .summary(let files):
            return summarize(files)
        }
    }

    static let help = """
        Windlet \(WindletVersion.current): adaptive fan control for Apple silicon Macs

        Usage: windlet <command> [options]

          status                Show temperatures, fan speeds and who controls the fans
          doctor                Check this Mac and this build
          simulate [scenario]   Run the real controller on a simulated Mac
          record                Print readings every 2 seconds, as one JSON record per line
          summary <file> ...    Sum up what “record” wrote
          adaptive              Ask the Windlet app to start an Adaptive session
          system                Give the fans back to macOS

        Options:
          status, doctor        --json
          simulate              --list, --seed <number>, --json
          record                --for <time>, --label <text>
          adaptive              --target <60 to 85>, --for <time>, --quiet, --battery

        A time looks like 90m, 2h or 1h30m. Only adaptive and system ever change anything.

        Exit codes:
          0  done
          1  the fans or sensors could not be read, or doctor found a problem
          2  wrong usage
          3  fan control is not available in this build or on this Mac
          4  the Windlet app or its fan service refused, or did not do what was asked
          5  it is not confirmed that Adaptive has ended and macOS has the fans
        """

    // MARK: - Reading

    private func status(json: Bool) async -> ExitCode {
        let report = await currentReport()
        environment.print(json ? Self.encode(report) : Listing.status(report))
        switch (report.phase, report.authority) {
        case (.unavailable, _): return .failure
        case (_, .unconfirmed): return .notWithSystem
        default: return .success
        }
    }

    /// The service knows more, but monitoring works without it.
    private func currentReport() async -> StatusReport {
        if case .status(let report, _)? = try? await environment.service?.send(.status) { return report }
        return await environment.monitor()
    }

    private func doctor(json: Bool) async -> ExitCode {
        let diagnosis = await environment.diagnose()
        environment.print(json ? Self.encode(diagnosis) : Listing.diagnosis(diagnosis))
        return diagnosis.hasProblems ? .failure : .success
    }

    private func simulate(_ name: String, seed: UInt64, json: Bool) async -> ExitCode {
        guard let scenario = Scenario.named(name) else { return .usage }
        let record = await scenario.run(seed: seed)
        environment.print(json ? Self.encode(record) : Listing.simulation(record))
        return record.macOSHasFans ? .success : .notWithSystem
    }

    // MARK: - Asking for changes

    /// What can overtake a request. The service does not say which of these it was.
    private static let otherEvents = """
        Something else came first: a return to System, another session or request, a different user, sleep, or a \
        restart of the app or the fan service. Nothing was changed. Ask again if you still want to.
        """

    /// The app owns every session. This only passes on a wish and reports what came of it.
    ///
    /// The wish is as old as the command. If it no longer counts, only the person can renew it, by asking
    /// again. Nothing here does that for them.
    private func adaptive(_ policy: AdaptivePolicy, timeLimit: Double?) async -> ExitCode {
        guard let service = environment.service else { return await explainMissingControl() }
        let request = AdaptiveRequest(policy: policy, timeLimit: timeLimit, madeAt: startedAt)
        do {
            switch try await service.send(.requestAdaptive(request)) {
            case .requestQueued: break
            case .rejected(.controlUnavailable(let blockers)): return refuse(blockers.map(\.text), as: .notAvailable)
            case .rejected(.superseded): return refuse(["The request arrived too late.", Self.otherEvents], as: .notDone)
            case .rejected(.requestExpired):
                return refuse([Rejection.requestExpired.summary, "Ask again if you still want to."], as: .notDone)
            case .rejected(let rejection): return refuse([rejection.summary], as: .notDone)
            default: return refuse([ServiceConnectionFailure.invalidReply.summary], as: .notDone)
            }
            // The service lets a request expire ten seconds after it was made.
            for _ in 0..<60 {
                await environment.pause(.milliseconds(250))
                switch try await service.send(.requestOutcome(id: request.id)) {
                case .requestOutcome(.waiting): continue
                case .requestOutcome(.accepted):
                    var text = "Adaptive is on with a target of \(policy.targetCelsius.degreesText)."
                    if let timeLimit { text += " It ends in \(Duration.seconds(timeLimit).shortText)." }
                    environment.print(text + " macOS keeps the fans until the Mac stays hot for a while.")
                    return .success
                case .requestOutcome(.declined): return refuse(["The Windlet app declined."], as: .notDone)
                case .requestOutcome(.expired): return refuse(["The Windlet app did not answer in time."], as: .notDone)
                case .requestOutcome(.cancelled):
                    return refuse(["The request was cancelled.", Self.otherEvents], as: .notDone)
                case .requestOutcome(.refused(let rejection)): return refuse([rejection.summary], as: .notDone)
                default: return refuse(["The request was lost."], as: .notDone)
                }
            }
            return refuse(["The Windlet app did not answer in time."], as: .notDone)
        } catch {
            return refuse([error.summary], as: .notDone)
        }
    }

    private func explainMissingControl() async -> ExitCode {
        let blockers = await environment.monitor().controlBlockers.map(\.text)
        return refuse(blockers + ["To see how it would behave, run “windlet simulate”."], as: .notAvailable)
    }

    /// Reports success only once the service has ended Adaptive and the fans themselves say that macOS
    /// has them. Either one alone is not enough: fans in automatic mode can be taken over a moment
    /// later by a session that nobody ended.
    private func system() async -> ExitCode {
        // Without a service nothing of Windlet could have taken them, so reading them is all there is.
        guard let service = environment.service else { return conclude(await environment.monitor()) }
        var isAcknowledged = false
        do {
            for _ in 0..<80 {
                switch try await service.send(isAcknowledged ? .status : .release(quitting: false)) {
                case .status(let report, _):
                    isAcknowledged = true
                    if report.authority != .returning { return conclude(report) }
                case .rejected(let rejection) where !isAcknowledged:
                    return refuse([rejection.summary], as: .notDone)
                case .rejected(let rejection):
                    return await explainMissingConfirmation(.refused(rejection), isAcknowledged: true)
                default:
                    return await explainMissingConfirmation(.invalidReply, isAcknowledged: isAcknowledged)
                }
                await environment.pause(.milliseconds(250))
            }
            return refuse(["The fans did not get back to macOS in time.", StatusReport.unconfirmedAdvice], as: .notWithSystem)
        } catch {
            return await explainMissingConfirmation(error, isAcknowledged: isAcknowledged)
        }
    }

    /// The service has the last word on its sessions. What the fans do right now is worth knowing, but
    /// it does not replace that.
    private func explainMissingConfirmation(
        _ failure: ServiceConnectionFailure, isAcknowledged: Bool
    ) async -> ExitCode {
        let seen = await environment.monitor()
        return refuse(
            [
                failure.summary,
                isAcknowledged
                    ? "It had accepted the request, but the return of the fans is not confirmed."
                    : "So it is not confirmed that Adaptive has ended.",
                "Right now: \(seen.authorityText)",
                StatusReport.unconfirmedAdvice,
            ],
            as: .notWithSystem
        )
    }

    private func conclude(_ report: StatusReport) -> ExitCode {
        switch report.authority {
        case .macOS where report.session != nil:
            return refuse(["Adaptive ended, but someone has started it again since."], as: .notDone)
        case .macOS:
            let end = report.source == .directReadOnly ? "" : "Adaptive is off. "
            environment.print("\(end)macOS controls the fans, confirmed by reading \(report.fans.count == 2 ? "both" : "them").")
            return .success
        case .otherController:
            return refuse([report.authorityText, "Windlet does not have them. Quit that app to return them."], as: .notWithSystem)
        case .windlet, .returning, .unconfirmed:
            return refuse([report.authorityText, report.returnAdvice], as: .notWithSystem)
        case .unknown:
            return refuse([report.authorityText, report.message.text], as: .notWithSystem)
        }
    }

    func refuse(_ sentences: [String], as code: ExitCode) -> ExitCode {
        environment.printError(sentences.joined(separator: " "))
        return code
    }

    private static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
