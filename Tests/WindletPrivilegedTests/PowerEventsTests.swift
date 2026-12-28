import Foundation
import IOKit
import os
import Testing
@testable import WindletCore
@testable import WindletPrivileged

/// The connection to macOS's sleep messages, with a stand-in for macOS.
@Suite(.timeLimit(.minutes(1))) struct PowerEventsTests {
    /// What macOS would do: send messages, and wait for the answers to some of them.
    private final class System: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (receive: PowerEvents.Receiver?.none, answers: [Int]()))
        private let queue = OSAllocatedUnfairLock<DispatchQueue?>(initialState: nil)

        /// - Parameter early: sent before `register` has returned.
        func register(_ queue: DispatchQueue, _ receive: @escaping PowerEvents.Receiver, early: UInt32? = nil) -> PowerEvents.Answer {
            state.withLock { $0.receive = receive }
            self.queue.withLock { $0 = queue }
            if let early { send(early, 7) }
            return { identifier in self.state.withLock { $0.answers.append(identifier) } }
        }

        func send(_ message: UInt32, _ identifier: Int) {
            let receive = state.withLock { $0.receive }
            queue.withLock { $0 }?.async { receive?(message, identifier) }
        }

        var answers: [Int] { state.withLock { $0.answers } }
    }

    private final class Diary: Sendable {
        private let lines = OSAllocatedUnfairLock(initialState: [String]())
        func note(_ line: String) { lines.withLock { $0.append(line) } }
        var text: [String] { lines.withLock { $0 } }
    }

    private func wait(for condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(1)) }
    }

    @Test func aRefusedRegistrationIsVisible() {
        let events = PowerEvents(register: { _, _ in nil }, isFullyAwake: { true }, willSleep: {}, didWake: {}, didChange: {})
        #expect(!events.warnsBeforeSleep)
    }

    @Test func sleepWaitsForTheFans() async throws {
        let system = System()
        let diary = Diary()
        let gate = OSAllocatedUnfairLock(initialState: false)
        let events = PowerEvents(
            register: { system.register($0, $1) },
            isFullyAwake: { true },
            willSleep: {
                diary.note("returning")
                while !gate.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
                diary.note("returned")
            },
            didWake: { diary.note("awake") },
            didChange: {}
        )
        #expect(events.warnsBeforeSleep)
        system.send(PowerEvents.Message.willSleep, 42)
        // The wake comes while the fans are still on their way. It must not overtake.
        system.send(PowerEvents.Message.hasPoweredOn, 0)
        try await wait { diary.text == ["returning"] }
        #expect(system.answers.isEmpty, "macOS has to wait")
        gate.withLock { $0 = true }
        try await wait { diary.text.count == 3 }
        #expect(diary.text == ["returning", "returned", "awake"])
        #expect(system.answers == [42], "one answer to the announcement, none to the wake")
    }

    /// The process starts while a sleeping Mac works in the background, and at that very moment the Mac
    /// wakes up. First comes what was true at the start.
    @Test func aStartInTheBackgroundCountsAsSleep() async throws {
        let system = System()
        let diary = Diary()
        let events = PowerEvents(
            register: { system.register($0, $1, early: PowerEvents.Message.hasPoweredOn) },
            isFullyAwake: { false },
            willSleep: { diary.note("asleep") },
            didWake: { diary.note("awake") },
            didChange: {}
        )
        #expect(events.beginsAsleep)
        try await wait { diary.text.contains("awake") }
        #expect(diary.text == ["asleep", "awake"])
        #expect(system.answers.isEmpty, "nobody asked")
    }

    /// Windlet never keeps a Mac awake that wants to sleep.
    @Test func idleSleepIsAlwaysAllowed() async throws {
        let system = System()
        let events = PowerEvents(
            register: { system.register($0, $1) }, isFullyAwake: { true },
            willSleep: {}, didWake: {}, didChange: {}
        )
        system.send(PowerEvents.Message.canSleep, 5)
        try await wait { system.answers == [5] }
        withExtendedLifetime(events) {}
    }

    /// The first question can arrive before the registration has even returned. It still gets an answer.
    @Test func theFirstQuestionIsAnsweredToo() async throws {
        let system = System()
        let events = PowerEvents(
            register: { system.register($0, $1, early: PowerEvents.Message.canSleep) }, isFullyAwake: { true },
            willSleep: {}, didWake: {}, didChange: {}
        )
        try await wait { system.answers == [7] }
        withExtendedLifetime(events) {}
    }

    /// Every attempt to reach the fans asks for permission again, and this process never gets it.
    /// Asks only. A test must not be able to write, whatever goes wrong.
    @Test func tryingAgainNeedsPermissionToo() {
        let transport = ReopeningWriteTransport()
        for _ in 0..<3 {
            #expect(throws: HardwareFailure.transport(kIOReturnNotPermitted)) { try transport.checkAccess() }
        }
    }
}
