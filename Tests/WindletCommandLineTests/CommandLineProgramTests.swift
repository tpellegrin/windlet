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

    /// A connection on which some requests get lost and others take their time.
    private struct SlowClient: ServiceClient {
        let client: LocalServiceClient
        let meanwhile: @Sendable (ServiceCommand) async -> Void
        let loses: @Sendable (ServiceCommand) -> Bool

        func send(_ command: ServiceCommand) async throws(ServiceConnectionFailure) -> ServiceReply {
            await meanwhile(command)
            if loses(command) { throw .timedOut }
            return try await client.send(command)
        }
    }

    /// The program as someone starts it right now.
    ///
    /// - Parameters:
    ///   - duringPause: what the rest of the world does while the program waits.
    ///   - beforeDelivery: what happens while a request is on its way to the service.
    ///   - loses: the requests that never reach the service.
    private func program(
        hasService: Bool = true,
        user: UInt32 = SimulatedMac.user,
        duringPause: @escaping @Sendable (SimulatedSession) async -> Void = { await $0.run(for: .milliseconds(250)) },
        beforeDelivery: @escaping @Sendable (ServiceCommand, SimulatedSession) async -> Void = { _, _ in },
        losing loses: @escaping @Sendable (ServiceCommand) -> Bool = { _ in false }
    ) async -> CommandLineProgram {
        let session = session
        let startedAt = session.mac.clock.now()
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
            service: hasService ? SlowClient(
                client: LocalServiceClient(service: service, peer: Peer(role: .commandLine, user: user)),
                meanwhile: { await beforeDelivery($0, session) },
                loses: loses
            ) : nil,
            diagnose: {
                await monitor.tick()
                let report = monitor.board.report()
                return Diagnosis(Diagnosis.Evidence(
                    host: SimulatedMac.host, build: .development, identity: nil, isLegacyControllerRunning: false,
                    possibleFanTools: [], service: nil, first: report, second: report
                ))
            },
            pause: { _ in await duringPause(session) },
            uptime: { session.mac.elapsed }
        ), startedAt: startedAt)
    }

    /// What the app does with a request from the command line.
    @Sendable private static func acceptingApp(_ session: SimulatedSession) async {
        guard case .status(_, let request?) = await session.send(.status) else { return }
        if case .began(let grant, _) = await session.send(.answerRequest(id: request.id, isAccepted: true)) {
            await session.keep(grant)
        }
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

    /// Windlet has asked both fans for the maximum, and only the second one has got it.
    @Test(arguments: [false, true])
    func statusKeepsARequestApartFromItsResult(isJSON: Bool) async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.configure { $0.looksBeforeTarget[0] = SimulatedMac.Looks(then: .failure) }
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        #expect(await program().run(isJSON ? ["status", "--json"] : ["status"]) == .success)
        guard isJSON else {
            #expect(output.text.contains(": Maximum cooling requested\n"))
            #expect(output.text.contains("Windlet is taking over the fans."))
            #expect(output.text.contains("Fan 1 has not accepted its speed yet."))
            return
        }
        let object = try #require(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any])
        let fans = try #require(object["fans"] as? [[String: Any]])
        #expect(fans.map { $0["requestedRPM"] as? Double } == [5348, 5776])
        #expect(fans.map { $0["commandedRPM"] as? Double } == [nil, 5776])
        #expect(fans.map { $0["check"] as? String } == ["pending", "settling"])
        #expect(object["areSpeedsReached"] as? Bool == false)
        #expect(object["schemaVersion"] as? Int == 1, "there is more in it, and nothing else has changed")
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
        #expect(session.mac.macOSHasFans)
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

    /// The return does not work, but one look says that macOS has the fan.
    @Test func systemDoesNotBlameAnotherAppForAFailure() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        session.mac.configure {
            $0.ignoresReturnOf = [1]
            $0.looksAtReturn[1] = SimulatedMac.Looks([.mode(.automatic)])
        }
        #expect(await program().run(["system"]) == .notWithSystem)
        #expect(session.mac.modes == [0, 1])
        #expect(output.errorText.contains("not confirmed"))
        #expect(!output.errorText.contains("Another app controls the fans"), "nobody knows that")
        #expect(await program().run(["status"]) == .notWithSystem)
    }

    @Test func systemWorksWithoutAService() async {
        #expect(await program(hasService: false).run(["system"]) == .success)
        session.mac.takeFansElsewhere(rpm: 3000)
        #expect(await program(hasService: false).run(["system"]) == .notWithSystem)
        #expect(output.errorText.contains("Another app"))
        #expect(session.mac.writes.isEmpty)
    }

    @Sendable private static func isRelease(_ command: ServiceCommand) -> Bool {
        if case .release = command { true } else { false }
    }

    /// Adaptive is armed and waits for heat, so the fans are in automatic mode all along.
    private func arm() async throws {
        await session.start()
        try await session.begin(.standard)
        await session.run(for: .seconds(4))
        #expect(session.mac.macOSHasFans)
    }

    @Test func systemIsNotDoneBecauseTheFansLookFine() async throws {
        try await arm()
        #expect(await program(losing: Self.isRelease).run(["system"]) == .notWithSystem)
        #expect(await session.report.session != nil, "the dangerous state: nobody ended it")
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("it is not confirmed that Adaptive has ended"))
        #expect(output.errorText.contains("Right now: macOS controls the fans."))
    }

    @Test func systemIsNotDoneBecauseSomeoneElseHasTheFans() async throws {
        try await arm()
        session.mac.takeFansElsewhere(rpm: 3000)
        #expect(await program(losing: Self.isRelease).run(["system"]) == .notWithSystem)
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("Right now: Another app controls the fans."))
    }

    @Test func anAcceptedRequestIsNotAConfirmedReturn() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(30))
        #expect(session.mac.modes == [1, 1])
        #expect(await program(losing: { $0 == .status }).run(["system"]) == .notWithSystem)
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("the return of the fans is not confirmed"))
    }

    @Test func systemPassesOnARefusal() async throws {
        try await arm()
        // Not the user at the screen, and not the one whose session it is.
        #expect(await program(user: 503).run(["system"]) == .notDone)
        #expect(output.errorText.contains("Only the user at the screen"))
        #expect(await session.report.session != nil)
    }

    @Test func systemNoticesANewStart() async throws {
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        await session.run(for: .seconds(30))
        session.mac.setTemperatures(cpu: 60, gpu: 50)
        let code = await program { session in
            await session.run(for: .seconds(1))
            _ = try? await session.begin(.standard)
        }.run(["system"])
        #expect(await session.report.session != nil)
        #expect(code == .notDone)
        #expect(output.errorText.contains("started it again since"))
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

    @Test func adaptiveSaysWhenAStopCameFirst() async {
        await session.start()
        #expect(await program { await $0.send(.release(quitting: false)) }.run(["adaptive"]) == .notDone)
        #expect(output.errorText.contains("cancelled"))
        #expect(output.errorText.contains("a return to System"))
        #expect(await session.report.session == nil)
    }

    /// The first message takes its time, for example until there is a connection. Before it arrives,
    /// someone chooses System in the app. The command is the older wish, and nobody renews it but a person.
    @Test func adaptiveDoesNotOvertakeAStop() async {
        await session.start()
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let late = await program(duringPause: Self.acceptingApp, beforeDelivery: { command, session in
            guard case .requestAdaptive = command else { return }
            attempts.withLock { $0 += 1 }
            await session.run(for: .seconds(1))
            await session.send(.release(quitting: false))
            await session.run(for: .seconds(1))
        })
        #expect(await late.run(["adaptive", "--target", "66"]) == .notDone)
        #expect(output.text.isEmpty)
        #expect(output.errorText.contains("arrived too late"))
        #expect(output.errorText.contains("Ask again"))
        #expect(attempts.withLock { $0 } == 1)
        await session.run(for: .seconds(60))
        #expect(await session.report.session == nil)
        #expect(session.mac.writes.isEmpty)

        // The same command once more, by a person who knows about the stop.
        #expect(await program(duringPause: Self.acceptingApp).run(["adaptive", "--target", "66"]) == .success)
        #expect(await session.run(for: .seconds(30)) { $0.authority == .windlet })
        #expect(await session.report.session?.configuredTarget == 66)
    }

    @Test func adaptiveSaysWhenItTookTooLong() async {
        await session.start()
        let code = await program(duringPause: Self.acceptingApp, beforeDelivery: { command, session in
            if case .requestAdaptive = command { await session.run(for: .seconds(10)) }
        }).run(["adaptive"])
        #expect(code == .notDone)
        #expect(output.errorText.contains("took too long"))
        #expect(await session.report.session == nil)
    }

    /// The app agrees, but by then the service has lost its access to the fans.
    @Test func adaptivePassesOnTheReasonForARefusal() async {
        await session.start()
        let code = await program { session in
            session.mac.configure { $0.isUnwritable = true }
            await Self.acceptingApp(session)
        }.run(["adaptive"])
        #expect(code == .notDone)
        #expect(output.errorText.contains("no write access"))
        #expect(await session.report.session == nil)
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

    /// Reading takes a few milliseconds of simulated time. They are not another minute, and no fan time.
    @Test(arguments: [
        ("inference", "Windlet had the fans for 12\u{00A0}min of 23\u{00A0}min."),
        ("idle", "macOS had the fans the whole time, 1\u{00A0}h."),
    ])
    func theSummaryOfASimulationIsExact(name: String, sentence: String) async {
        #expect(await program(hasService: false).run(["simulate", name]) == .success)
        #expect(output.text.contains(sentence))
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

    /// What a Mac reports on which these sensors give nothing, and what `doctor` makes of it.
    private func diagnose(without sensors: Set<String>) async -> (report: StatusReport, finding: Diagnosis.Finding?) {
        let mac = SimulatedMac()
        mac.configure { $0.missingSensors = sensors }
        let monitor = mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await monitor.start()
        let report = monitor.board.report()
        let diagnosis = await diagnose { ($0.first, $0.second) = (report, report) }
        return (report, diagnosis.findings.first { $0.subject == "Sensors" })
    }

    @Test func aMissingSensorIsCounted() async {
        let (report, finding) = await diagnose(without: ["Tp01"])
        #expect(finding?.level == .problem)
        #expect(finding?.text.hasPrefix("Only 13 of 14 sensors can be read. The others read CPU ") == true, "\(finding?.text ?? "")")
        #expect(finding?.text.hasSuffix("but the hottest may be missing.") == true, "\(finding?.text ?? "")")
        #expect(Listing.status(report).contains("13 of 14"))
    }

    /// The GPU happens to be switched off while someone runs `doctor`. That must not read like a defect.
    @Test func aGPUThatIsSwitchedOffIsExplained() async {
        let (_, finding) = await diagnose(without: ["Tg05", "Tg0D", "Tg0L", "Tg0T"])
        #expect(finding?.level == .problem)
        #expect(finding?.text.hasPrefix("Only 10 of 14 sensors can be read. ") == true, "\(finding?.text ?? "")")
        #expect(finding?.text.hasSuffix("That also happens while the GPU is switched off.") == true, "\(finding?.text ?? "")")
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

    /// `doctor` sees a forced fan and nothing else. Its own service knows more.
    @Test func theServiceKnowsWhoseFansTheyAre() async throws {
        let session = SimulatedSession()
        await session.start()
        try await session.begin(.standard)
        session.mac.setTemperatures(cpu: 97, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .windlet })
        let monitor = session.mac.makeService(blockers: [.developmentBuild], canWrite: false)
        await monitor.start()
        let direct = monitor.board.report()
        #expect(direct.authority == .otherController)

        var service = await session.report
        #expect(level("Fan control", in: await diagnose { ($0.second, $0.service) = (direct, .success(service)) }) == .ok)
        await session.send(.release(quitting: false))
        session.mac.takeFansElsewhere(rpm: 3000)
        await session.run(for: .seconds(5))
        service = await session.report
        #expect(service.authority == .unconfirmed)
        let diagnosis = await diagnose { ($0.second, $0.service) = (direct, .success(service)) }
        #expect(level("Fan control", in: diagnosis) == .problem)
        let text = try #require(diagnosis.findings.first { $0.subject == "Fan control" }?.text)
        #expect(text.contains("not confirmed") && text.contains("Another app may have them"), "\(text)")
        // Without a service that knows better, forced fans are somebody else's.
        #expect(level("Fan control", in: await diagnose { $0.second = direct }) == .note)
    }

    @Test func anImpostorServiceIsAProblem() async {
        #expect(level("Fan service", in: await diagnose { $0.service = .failure(.wrongIdentity) }) == .problem)
        #expect(level("Fan service", in: await diagnose { $0.service = .failure(.unreachable) }) == .note)
    }
}
