import Foundation
import os
import Testing
@testable import WindletClient
@testable import WindletCommandLine
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// Runs the program against the production service on a simulated Mac.
@Suite struct CommandLineProgramTests {
    private final class Output: Sendable {
        private let lines = OSAllocatedUnfairLock(initialState: (out: [String](), error: [String]()))
        var text: String { lines.withLock { $0.out.joined(separator: "\n") } }
        var errorText: String { lines.withLock { $0.error.joined(separator: "\n") } }
        func print(_ line: String) { lines.withLock { $0.out.append(line) } }
        func printError(_ line: String) { lines.withLock { $0.error.append(line) } }
    }

    private let session = SimulatedSession()
    private let output = Output()

    /// - Parameter duringPause: what the rest of the world does while the program waits.
    private func program(
        hasService: Bool = true,
        duringPause: @escaping @Sendable (SimulatedSession) async -> Void = { await $0.run(for: .milliseconds(250)) }
    ) async -> CommandLineProgram {
        let session = session
        let service = await session.service
        let monitor = session.mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await monitor.start()
        return CommandLineProgram(environment: CommandLineProgram.Environment(
            print: output.print,
            printError: output.printError,
            monitor: {
                await monitor.tick()
                return monitor.board.report()
            },
            service: hasService
                ? LocalServiceClient(service: service, peer: Peer(role: .commandLine, user: SimulatedMac.user)) : nil,
            diagnose: {
                await monitor.tick()
                let report = monitor.board.report()
                return Diagnosis(Diagnosis.Evidence(
                    host: SimulatedMac.host, build: .development, identity: nil, isLegacyControllerRunning: false,
                    possibleFanTools: [], service: nil, first: report, second: report
                ))
            },
            pause: { _ in await duringPause(session) }
        ))
    }

    /// What the app does with a request from the command line.
    @Sendable private static func acceptingApp(_ session: SimulatedSession) async {
        guard case .status(_, let request?) = await session.send(.status) else { return }
        let began = (try? await session.begin(request.policy, timeLimit: request.timeLimit)) != nil
        await session.send(.answerRequest(id: request.id, isAccepted: began))
    }

    // MARK: - Reading

    @Test func readingCommandsWriteNothing() async {
        await session.start()
        session.mac.setTemperatures(cpu: 99, gpu: 95)
        let program = await program()
        for arguments in [["status"], ["status", "--json"], ["doctor"], ["doctor", "--json"], ["--version"], ["help"]] {
            #expect(await program.run(arguments) == .success)
        }
        #expect(session.mac.writes.isEmpty)
        #expect(session.mac.load() == .none)
    }

    @Test func statusIsValidJSONWithAVersion() async throws {
        await session.start()
        await session.run(for: .seconds(1))
        #expect(await program().run(["status", "--json"]) == .success)
        let report = try JSONDecoder().decode(StatusReport.self, from: Data(output.text.utf8))
        #expect(report.schemaVersion == 1)
        #expect(report.source == .simulation)
        #expect(report.authority == .macOS)
        #expect(report.fans.count == 2)
    }

    @Test func statusSaysSoWhenNothingCanBeRead() async {
        session.mac.configure { $0.isUnreachable = true }
        #expect(await program(hasService: false).run(["status"]) == .failure)
        #expect(output.text.contains("unknown who controls the fans"))
        #expect(!output.text.contains("macOS controls"))
    }

    @Test func statusReportsAnUnconfirmedReturn() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(30))
        session.mac.configure { $0.refusesReturnOf = [0] }
        await session.send(.release(quitting: false))
        await session.run(for: .seconds(30))
        #expect(await program().run(["status"]) == .notWithSystem)
        #expect(output.text.contains("not confirmed"))
    }

    // MARK: - System

    @Test func systemWaitsForTheConfirmation() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(30))
        #expect(session.mac.modes == [1, 1])
        #expect(await program().run(["system"]) == .success)
        #expect(session.mac.modes == [0, 0])
        #expect(output.text.contains("confirmed by reading both"))
    }

    @Test func systemAdmitsAFailure() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(30))
        session.mac.configure { $0.ignoresReturnOf = [1] }
        #expect(await program().run(["system"]) == .notWithSystem)
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("shut the Mac down"))
    }

    @Test func systemWorksWithoutAService() async {
        #expect(await program(hasService: false).run(["system"]) == .success)
        session.mac.takeFansElsewhere(rpm: 3000)
        #expect(await program(hasService: false).run(["system"]) == .notWithSystem)
        #expect(output.errorText.contains("Another app"))
        #expect(session.mac.writes.isEmpty)
    }

    // MARK: - Adaptive

    @Test func adaptiveIsStartedByTheApp() async {
        await session.start()
        let code = await program(duringPause: Self.acceptingApp).run(["adaptive", "--target", "70", "--for", "2h"])
        #expect(code == .success, "\(output.errorText)")
        #expect(output.text.contains("70\u{00A0}°C"))
        #expect(output.text.contains("2\u{00A0}h"))
        #expect(await session.report.session?.configuredTarget == 70)
        #expect(await session.report.session?.secondsRemaining == 7200)
    }

    @Test func adaptiveNeedsTheApp() async {
        await session.service.start()
        await session.service.tick()
        #expect(await program().run(["adaptive"]) == .notDone)
        #expect(output.errorText.contains("Open the Windlet app"))
    }

    @Test func adaptiveDoesNotWaitForeverForTheApp() async {
        await session.start()
        #expect(await program().run(["adaptive"]) == .notDone)
        #expect(output.errorText.contains("did not answer"))
        #expect(await session.report.session == nil)
    }

    @Test func adaptiveCanBeDeclined() async {
        await session.start()
        let code = await program { session in
            guard case .status(_, let request?) = await session.send(.status) else { return }
            await session.send(.answerRequest(id: request.id, isAccepted: false))
        }.run(["adaptive"])
        #expect(code == .notDone)
        #expect(output.errorText.contains("declined"))
    }

    @Test func adaptiveExplainsWhyThisBuildCannot() async {
        #expect(await program(hasService: false).run(["adaptive"]) == .notAvailable)
        #expect(output.errorText.contains("development build"))
        #expect(output.errorText.contains("windlet simulate"))
    }

    // MARK: - Simulation

    /// Every scenario tells its story and ends with macOS in charge.
    @Test(arguments: Scenario.all.map(\.name))
    func everyScenarioEndsWithMacOSInCharge(name: String) async throws {
        #expect(await program(hasService: false).run(["simulate", name, "--json"]) == .success)
        let record = try JSONDecoder().decode(SimulationRecord.self, from: Data(output.text.utf8))
        #expect(record.scenario == name)
        #expect(record.macOSHasFans)
        #expect(record.final.source == .simulation)
        #expect(record.notice.contains("Synthetic"))
        #expect(record.metrics.takeovers == 0 || record.final.lastRelease?.isConfirmed != false)
    }

    @Test func theSameSeedGivesTheSameRun() async {
        let first = await Scenario.named("builds")!.run(seed: 3)
        let second = await Scenario.named("builds")!.run(seed: 3)
        let other = await Scenario.named("builds")!.run(seed: 4)
        #expect(first.samples == second.samples)
        #expect(first.events == second.events)
        #expect(first.samples != other.samples)
    }

    @Test func simulationsAreLabelledForPeopleToo() async {
        #expect(await program(hasService: false).run(["simulate", "lost-sensors"]) == .success)
        #expect(output.text.hasPrefix("SIMULATION"))
        #expect(output.text.contains("Synthetic data"))
        #expect(output.text.contains("All CPU temperature sensors are missing"))
    }

    @Test func wrongUsageHasItsOwnCode() async {
        #expect(await program().run(["adaptive", "--target", "20"]) == .usage)
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("between 60 and 85"))
    }
}

@Suite struct DiagnosisTests {
    private func diagnose(_ change: (inout Diagnosis.Evidence) -> Void = { _ in }) async -> Diagnosis {
        let mac = SimulatedMac()
        let monitor = mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await monitor.start()
        await monitor.tick()
        let first = monitor.board.report()
        mac.advance(by: .seconds(1))
        await monitor.tick()
        var evidence = Diagnosis.Evidence(
            host: HostIdentity(model: "MacBookPro18,2", systemVersion: "27.2", systemBuild: "26B123"),
            build: .development, identity: nil, isLegacyControllerRunning: false, possibleFanTools: [], service: nil,
            first: first, second: monitor.board.report()
        )
        change(&evidence)
        return Diagnosis(evidence)
    }

    private func level(_ subject: String, in diagnosis: Diagnosis) -> Diagnosis.Level? {
        diagnosis.findings.first { $0.subject == subject }?.level
    }

    @Test func aHealthyMacHasNoProblems() async {
        let diagnosis = await diagnose()
        #expect(!diagnosis.hasProblems)
        #expect(level("Sensors", in: diagnosis) == .ok)
        #expect(level("Fan control", in: diagnosis) == .ok)
    }

    @Test func theOldServiceIsAProblem() async {
        let diagnosis = await diagnose { $0.isLegacyControllerRunning = true }
        #expect(level("Other tools", in: diagnosis) == .problem)
    }

    @Test func valuesThatStandStillAreMentioned() async {
        let diagnosis = await diagnose { $0.second = $0.first }
        #expect(level("Sensors", in: diagnosis) == .note)
    }

    @Test func unknownMacsAreNotTreatedAsBroken() async {
        let diagnosis = await diagnose { $0.host.model = "Mac16,1" }
        #expect(!diagnosis.hasProblems)
        #expect(level("Sensors", in: diagnosis) == .note)
    }

    @Test func anImpostorServiceIsAProblem() async {
        #expect(level("Fan service", in: await diagnose { $0.service = .failure(.wrongIdentity) }) == .problem)
        #expect(level("Fan service", in: await diagnose { $0.service = .failure(.unreachable) }) == .note)
    }
}
