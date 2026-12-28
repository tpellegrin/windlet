import WindletCore
import WindletHardware

extension SimulatedMac {
    /// What the next looks at the mode of a single fan find, whatever the fan really does.
    ///
    /// The service looks at one fan on its own right before it sends a target, and at every fan while it
    /// waits for a return. Such a look can fail or be wrong although the complete reading a moment
    /// earlier was fine. To the SMC both are the same question, so this fault sits right above it.
    public struct Looks: Hashable, Sendable {
        public enum Answer: Hashable, Sendable {
            case truth
            case failure
            case mode(FanMode)
        }

        /// Used up one by one.
        fileprivate var next: [Answer]
        /// What every look after those finds.
        fileprivate let rest: Answer

        public init(_ next: [Answer] = [], then rest: Answer = .truth) {
            self.next = next
            self.rest = rest
        }

        fileprivate mutating func take() -> Answer { next.isEmpty ? rest : next.removeFirst() }
    }

    /// A look that did not find the truth.
    public struct FalseLook: Hashable, Sendable {
        public let at: Duration
        public let fan: Int
        /// Taken right before a target, and not while waiting for a return.
        public let isBeforeTarget: Bool
        public let answer: Looks.Answer
    }
}

/// The production reader, except for the single looks that are meant to go wrong.
struct SimulatedReader: FanHardwareReading {
    private let mac: SimulatedMac
    private let reader: SMCFanReader
    /// Fans that were taken over before this one was made are not held by whoever uses it.
    private let earlierWrites: Int

    init(_ mac: SimulatedMac) {
        self.mac = mac
        reader = SMCFanReader(transport: mac, model: SimulatedMac.host.model, clock: mac.clock)
        earlierWrites = mac.writes.count
    }

    func mode(of fan: FanID) throws(HardwareFailure) -> FanMode {
        // The exchange itself always happens, so that runs with and without a fault share their timing.
        let truth = Result { () throws(HardwareFailure) in try reader.mode(of: fan) }
        switch mac.look(at: fan.index, since: earlierWrites) {
        case .truth: return try truth.get()
        case .failure: throw .device(0x86)
        case .mode(let mode): return mode
        }
    }

    func discover() throws(HardwareFailure) -> HardwareInventory { try reader.discover() }
    func target(of fan: FanID) throws(HardwareFailure) -> Double { try reader.target(of: fan) }
    func sample(
        _ inventory: HardwareInventory, while shouldContinue: () -> Bool
    ) throws(HardwareFailure) -> HardwareSample { try reader.sample(inventory, while: shouldContinue) }
}

extension SimulatedMac.State {
    /// - Parameter earlierWrites: how many writes were not made by whoever is looking.
    mutating func look(at fan: Int, since earlierWrites: Int) -> SimulatedMac.Looks.Answer {
        let isBeforeTarget = modeCommands[fan].map { $0.isForced && $0.number >= earlierWrites } ?? false
        let answer = isBeforeTarget
            ? faults.looksBeforeTarget[fan]?.take() ?? .truth
            : faults.looksAtReturn[fan]?.take() ?? .truth
        if answer != .truth {
            falseLooks.append(SimulatedMac.FalseLook(
                at: clock, fan: fan, isBeforeTarget: isBeforeTarget, answer: answer
            ))
        }
        return answer
    }
}
