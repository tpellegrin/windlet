import Testing
@testable import WindletCommandLine
import WindletCore

@Suite struct InvocationTests {
    private func parse(_ line: String) throws -> Invocation {
        try Invocation(line.split(separator: " ").map(String.init))
    }

    @Test func understandsEveryDocumentedForm() throws {
        #expect(try parse("") == .help)
        #expect(try parse("--help") == .help)
        #expect(try parse("--version") == .version)
        #expect(try parse("status") == .status(json: false))
        #expect(try parse("status --json") == .status(json: true))
        #expect(try parse("doctor --json") == .doctor(json: true))
        #expect(try parse("system") == .system)
        #expect(try parse("simulate") == .simulate(scenario: "inference", seed: 1, json: false))
        #expect(try parse("simulate --list") == .listScenarios)
        #expect(try parse("simulate stopped-fan --seed 7 --json") == .simulate(scenario: "stopped-fan", seed: 7, json: true))
        #expect(try parse("simulate --seed=7 stopped-fan") == .simulate(scenario: "stopped-fan", seed: 7, json: false))
    }

    @Test func buildsACheckedPolicy() throws {
        #expect(try parse("adaptive") == .adaptive(.standard, timeLimit: nil))
        let policy = try AdaptivePolicy(targetCelsius: 70, style: .quiet, runsOnBattery: true)
        #expect(try parse("adaptive --target 70 --for 1h30m --quiet --battery") == .adaptive(policy, timeLimit: 5400))
    }

    @Test(arguments: [
        "adaptive --target 59", "adaptive --target 86", "adaptive --target nan", "adaptive --target inf",
        "adaptive --target warm", "adaptive --target", "adaptive --for 30s", "adaptive --for 25h", "adaptive --for 0m",
        "adaptive --for", "adaptive --rpm 3000", "adaptive 70", "status now", "system --force", "simulate nothing",
        "simulate --seed -1", "simulate --seed", "simulate inference builds", "fan 0 3000", "set 0 3000", "auto",
    ])
    func refusesEverythingElse(line: String) {
        #expect(throws: Invocation.UsageError.self) { try parse(line) }
    }

    @Test func readsTimes() {
        #expect(Invocation.seconds(from: "90m") == 5400)
        #expect(Invocation.seconds(from: "2h") == 7200)
        #expect(Invocation.seconds(from: "1h30m") == 5400)
        for text in ["", "h", "90", "30m1h", "1h1h", "-5m", "1.5h", "999999m", "٣h"] {
            #expect(Invocation.seconds(from: text) == nil, "\(text)")
        }
    }
}
