import WindletCore
import WindletSimulation

/// What the user asked for, fully checked before anything runs.
enum Invocation: Equatable {
    case help
    case version
    case status(json: Bool)
    case doctor(json: Bool)
    case listScenarios
    case simulate(scenario: String, seed: UInt64, json: Bool)
    case adaptive(AdaptivePolicy, timeLimit: Double?)
    case system
    case record(label: String?, seconds: Double?)
    case summary(files: [String])

    struct UsageError: Error, Equatable {
        let message: String

        init(_ message: String) {
            self.message = message
        }
    }

    init(_ arguments: [String]) throws(UsageError) {
        var arguments = Arguments(arguments)
        guard let command = arguments.next() else {
            self = .help
            return
        }
        switch command {
        case "help", "--help", "-h":
            self = .help
            return
        case "version", "--version":
            self = .version
        case "status":
            self = .status(json: arguments.takeFlag("--json"))
        case "doctor":
            self = .doctor(json: arguments.takeFlag("--json"))
        case "system":
            self = .system
        case "simulate":
            self = try Self.simulate(&arguments)
        case "adaptive":
            self = try Self.adaptive(&arguments)
        case "record":
            self = .record(label: try arguments.takeValue("--label"), seconds: try arguments.takeTimeLimit())
        case "summary":
            var files: [String] = []
            while let file = arguments.next() { files.append(file) }
            guard !files.isEmpty else { throw UsageError("“windlet summary” needs the name of a recording.") }
            self = .summary(files: files)
        default:
            throw UsageError("There is no command “\(command)”.")
        }
        if let extra = arguments.next() {
            throw UsageError("“\(extra)” does not belong to “windlet \(command)”.")
        }
    }

    private static func simulate(_ arguments: inout Arguments) throws(UsageError) -> Invocation {
        if arguments.takeFlag("--list") { return .listScenarios }
        let json = arguments.takeFlag("--json")
        var seed: UInt64 = 1
        if let text = try arguments.takeValue("--seed") {
            guard let number = UInt64(text) else { throw UsageError("--seed needs a whole number.") }
            seed = number
        }
        let name = arguments.next() ?? "inference"
        guard Scenario.named(name) != nil else {
            throw UsageError("There is no scenario “\(name)”. See “windlet simulate --list”.")
        }
        return .simulate(scenario: name, seed: seed, json: json)
    }

    private static func adaptive(_ arguments: inout Arguments) throws(UsageError) -> Invocation {
        let isQuiet = arguments.takeFlag("--quiet")
        let runsOnBattery = arguments.takeFlag("--battery")
        var target = AdaptivePolicy.defaultTarget
        if let text = try arguments.takeValue("--target") {
            guard let number = Double(text) else { throw UsageError("--target needs a temperature in °C.") }
            target = number
        }
        let limit = try arguments.takeTimeLimit()
        do {
            let policy = try AdaptivePolicy(
                targetCelsius: target, style: isQuiet ? .quiet : .balanced, runsOnBattery: runsOnBattery
            )
            return .adaptive(policy, timeLimit: limit)
        } catch {
            throw UsageError(error.message)
        }
    }

    /// Understands `90m`, `2h` and `1h30m`.
    static func seconds(from text: String) -> Double? {
        var total = 0.0
        var digits = ""
        var units = ["h", "m"][...]
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
                continue
            }
            guard let index = units.firstIndex(of: String(character)), let number = Double(digits), digits.count <= 5 else {
                return nil
            }
            total += number * (character == "h" ? 3600 : 60)
            digits = ""
            units = units[(index + 1)...]
        }
        return digits.isEmpty && !text.isEmpty ? total : nil
    }
}

private struct Arguments {
    private var remaining: [String]

    init(_ arguments: [String]) {
        remaining = arguments
    }

    mutating func next() -> String? {
        remaining.isEmpty ? nil : remaining.removeFirst()
    }

    mutating func takeFlag(_ name: String) -> Bool {
        guard let index = remaining.firstIndex(of: name) else { return false }
        remaining.remove(at: index)
        return true
    }

    mutating func takeTimeLimit() throws(Invocation.UsageError) -> Double? {
        guard let text = try takeValue("--for") else { return nil }
        guard let seconds = Invocation.seconds(from: text), (60...86_400).contains(seconds) else {
            throw Invocation.UsageError("--for needs a time between 1m and 24h, for example 90m or 1h30m.")
        }
        return seconds
    }

    /// Accepts `--name value` and `--name=value`.
    mutating func takeValue(_ name: String) throws(Invocation.UsageError) -> String? {
        if let index = remaining.firstIndex(where: { $0.hasPrefix(name + "=") }) {
            return String(remaining.remove(at: index).dropFirst(name.count + 1))
        }
        guard let index = remaining.firstIndex(of: name) else { return nil }
        guard index + 1 < remaining.count else { throw Invocation.UsageError("\(name) needs a value.") }
        let value = remaining[index + 1]
        remaining.removeSubrange(index...(index + 1))
        return value
    }
}
