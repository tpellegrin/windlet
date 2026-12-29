import Testing
@testable import WindletCore
@testable import WindletService
@testable import WindletSimulation

/// The deadline table of docs/safety.md, row by row. Every event happens at several moments between
/// two control cycles, because most of the time it takes is waiting for one.
///
/// A cycle runs exactly when the service asks for it, which is what `ServiceLoop` does in windletd; see
/// `SchedulingTests`. The hardware answers at once here, so these are the times of the software alone.
@Suite struct DeadlineTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let event: String
        let limit: Double
        /// Where it ends: normally with both fans in automatic mode, confirmed.
        var end: @Sendable (StatusReport) -> Bool = { $0.authority == .macOS }
        let cause: @Sendable (SimulatedSession) async -> Void

        var testDescription: String { event }
    }

    static let offsets: [Double] = [0.001, 0.5, 1, 1.5, 1.999]

    static let rows: [Row] = [
        Row(event: "Return to System", limit: 1) { await $0.send(.release(quitting: false)) },
        Row(event: "Quit", limit: 1) { await $0.send(.release(quitting: true)) },
        Row(event: "App crash", limit: 1) { await $0.crashApp() },
        Row(event: "Service stop", limit: 1) { await $0.service.stop() },
        Row(event: "Sleep", limit: 1) { await $0.service.prepareForSleep() },
        Row(event: "New service instance, from its start", limit: 1) { await $0.restartService() },
        Row(event: "Battery power", limit: 3) { $0.mac.setConditions { $0.power = .battery } },
        Row(event: "User switch", limit: 3) { $0.mac.setConditions { $0.activeUser = 502 } },
        Row(event: "Fan 1 taken by something else", limit: 3) { $0.mac.reclaimFan(0) },
        Row(event: "Fan 2 taken by something else", limit: 3) { $0.mac.reclaimFan(1) },
        Row(event: "One sensor lost", limit: 4) { $0.mac.configure { $0.missingSensors = ["Tp0D"] } },
        Row(event: "CPU sensors lost", limit: 4) { $0.mac.configure { $0.missingSensors = keys(.cpu) } },
        Row(event: "GPU sensors lost", limit: 4) { $0.mac.configure { $0.missingSensors = keys(.gpu) } },
        Row(event: "Damaged reading", limit: 4) { $0.mac.configure { $0.sensorOverrides = ["Tp01": .nan] } },
        Row(event: "Impossible reading", limit: 4) { $0.mac.configure { $0.sensorOverrides = ["Tg0T": 400] } },
        Row(event: "App hangs", limit: 11) { await $0.hangApp() },
        Row(event: "Frozen readings", limit: 14) { $0.mac.configure { $0.isFrozen = true } },
        // The next decision: one cycle, and the time it takes to read. Both fans have accepted the
        // maximum by then. How long they take to get there is up to them.
        Row(event: "Maximum cooling, pressure", limit: 2.01, end: { hasAcceptedMaximum($0) }) {
            $0.mac.setConditions { $0.pressure = .serious }
        },
        Row(event: "Maximum cooling, extreme heat", limit: 2.01, end: { hasAcceptedMaximum($0) }) {
            $0.mac.setTemperatures(cpu: 60, gpu: 96)
        },
        Row(event: "A return that does not work, until reported", limit: 15, end: { $0.authority == .unconfirmed }) {
            $0.mac.configure { $0.ignoresReturnOf = [1] }
            await $0.send(.release(quitting: false))
        },
        Row(event: "A return that is refused, until reported", limit: 15, end: { $0.authority == .unconfirmed }) {
            $0.mac.configure { $0.refusesReturnOf = [0, 1] }
            await $0.send(.release(quitting: false))
        },
    ]

    private static func hasAcceptedMaximum(_ report: StatusReport) -> Bool {
        report.phase == .protecting && report.fans.allSatisfy { $0.commandedRPM == $0.maximumRPM }
    }

    private static func keys(_ group: SensorGroup) -> Set<String> {
        Set(ModelProfile.macBookPro16M1Max.requiredSensors.filter { $0.group == group }.map(\.key))
    }

    /// How long the steps took, counted from the event itself and not from when the service noticed.
    private struct Steps {
        /// The first command that gives a fan back.
        var firstAttempt = 0.0
        /// The first look that finds every fan in automatic mode.
        var allAutomatic = 0.0
        /// The second one, or whatever else ends the row.
        var end = 0.0

        mutating func add(_ other: Steps) {
            firstAttempt = max(firstAttempt, other.firstAttempt)
            allAutomatic = max(allAutomatic, other.allAutomatic)
            end = max(end, other.end)
        }
    }

    private func steps(of session: SimulatedSession, since start: Duration, writesBefore: Int) async -> Steps {
        let mac = session.mac
        let first = mac.writes.dropFirst(writesBefore).first { $0.kind == .returnToAutomatic }
        var steps = Steps(end: (mac.elapsed - start).inSeconds)
        if let first { steps.firstAttempt = (first.startedAt - start).inSeconds }
        if case .handoffConfirmed(let timing, _)? = await session.events.last?.event {
            steps.allAutomatic = steps.end - (timing.toConfirmation - timing.toAllAutomatic).inSeconds
        }
        return steps
    }

    @Test(arguments: rows)
    func keeps(row: Row) async throws {
        var slowest = Steps()
        for offset in Self.offsets {
            let session = try await SimulatedSession.inControl(cpu: 76)
            await session.runToNextCycle()
            await session.run(for: .seconds(offset))
            #expect(session.mac.modes == [1, 1], "Windlet has both fans when it happens")
            let start = session.mac.elapsed
            let writes = session.mac.writes.count
            await row.cause(session)
            #expect(await session.run(for: .seconds(60), until: row.end))
            let steps = await steps(of: session, since: start, writesBefore: writes)
            #expect(steps.end <= row.limit, "\(offset) s after a cycle it took \(steps.end) s")
            slowest.add(steps)
        }
        show(slowest, row.event, limit: row.limit)
    }

    /// The numbers in docs/safety.md. `Scripts/swift-test.sh --filter DeadlineTests` prints them.
    private func show(_ steps: Steps, _ event: String, limit: Double) {
        let numbers = [steps.firstAttempt, steps.allAutomatic, steps.end].map { ($0 * 100).rounded() / 100 }
        print("Deadline: \(event) | \(limit) | \(numbers.map(\.description).joined(separator: " | "))")
    }

    /// Fans that take commands and do something else need a command first, so the clock starts with it.
    @Test(arguments: offsets)
    func noticesAFanThatKeepsAnotherTarget(offset: Double) async throws {
        let session = try await SimulatedSession.inControl(cpu: 74)
        await session.runToNextCycle()
        await session.run(for: .seconds(offset))
        session.mac.configure { $0.discardsTargetOf = [1] }
        let before = session.mac.writes.count
        session.mac.setTemperatures(cpu: 84, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS })
        let ignored = try #require(session.mac.writes.dropFirst(before).first { write in
            if case .target = write.kind { write.fan == 1 } else { false }
        })
        let steps = await steps(of: session, since: ignored.at, writesBefore: before)
        #expect(steps.end <= 4)
        show(steps, "A fan keeps another target, \(offset) s after a cycle", limit: 4)
        guard case .fan(FanID(1), .targetNotKept)? = await session.releaseReasons.first else {
            Issue.record("expected the discarded target to be the reason")
            return
        }
    }

    /// A target that was never sent. The clock starts with the first look that failed.
    @Test(arguments: offsets, [true, false])
    func noticesAFanThatDoesNotGetItsTarget(offset: Double, isProtective: Bool) async throws {
        let session = try await SimulatedSession.inControl(cpu: 74)
        await session.runToNextCycle()
        await session.run(for: .seconds(offset))
        let mac = session.mac
        mac.configure { $0.looksBeforeTarget[1] = SimulatedMac.Looks(then: .failure) }
        let before = mac.writes.count
        mac.setTemperatures(cpu: isProtective ? 97 : 84, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS })
        let missed = try #require(mac.falseLooks.first)
        let steps = await steps(of: session, since: missed.at, writesBefore: before)
        #expect(steps.firstAttempt <= 2)
        #expect(steps.end <= 3)
        show(steps, "A fan does not get its target\(isProtective ? ", maximum" : ""), \(offset) s after a cycle", limit: 3)
    }

    /// The slow case. The fan turns as before, so only the missing change gives it away, and every fan
    /// gets ten seconds for a change. The clock starts with the first speed that is out of reach.
    @Test(arguments: offsets)
    func noticesAFanThatDoesNotSpeedUp(offset: Double) async throws {
        let session = try await SimulatedSession.inControl(cpu: 74)
        await session.runToNextCycle()
        await session.run(for: .seconds(offset))
        let speed = session.mac.speeds[1]
        session.mac.configure { $0.stuckSpeed = [1: speed] }
        let before = session.mac.writes.count
        session.mac.setTemperatures(cpu: 84, gpu: 60)
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS })
        let ignored = try #require(session.mac.writes.dropFirst(before).first { write in
            if case .target(let rpm) = write.kind { write.fan == 1 && rpm - speed > max(200, rpm * 0.1) } else { false }
        })
        let steps = await steps(of: session, since: ignored.at, writesBefore: before)
        #expect((10...15).contains(steps.end), "\(steps.end) s")
        show(steps, "A fan does not speed up, \(offset) s after a cycle", limit: 15)
        guard case .fan(FanID(1), .speedMismatch)? = await session.releaseReasons.first else {
            Issue.record("expected the missing speed to be the reason")
            return
        }
    }

    @Test(arguments: offsets)
    func noticesAFanThatStops(offset: Double) async throws {
        let session = try await SimulatedSession.inControl(cpu: 76)
        await session.runToNextCycle()
        await session.run(for: .seconds(offset))
        let start = session.mac.elapsed
        let before = session.mac.writes.count
        session.mac.configure { $0.stuckSpeed = [1: 0] }
        #expect(await session.run(for: .seconds(60)) { $0.authority == .macOS })
        let steps = await steps(of: session, since: start, writesBefore: before)
        #expect(steps.end <= 15)
        show(steps, "A fan stops, \(offset) s after a cycle", limit: 15)
        guard case .fan(FanID(1), .speedMismatch)? = await session.releaseReasons.first else {
            Issue.record("expected the missing speed to be the reason")
            return
        }
    }
}
