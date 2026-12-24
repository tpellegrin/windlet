import Darwin
import Foundation
import os
import WindletCore
import WindletHardware
import WindletService
import WindletXPC

/// The whole of windletd: check whether it may run, connect the parts, and stay until not needed.
public enum FanServiceProgram {
    /// Without clients, a session or fans to return, the process ends. launchd starts it again as
    /// soon as someone connects.
    private static let idleLimit: Duration = .seconds(30)
    /// macOS allows 30 seconds before it sleeps anyway.
    private static let sleepLimit: Duration = .seconds(10)
    /// launchd kills the process 20 seconds after asking it to stop.
    private static let stopLimit: Duration = .seconds(15)

    public static func run() -> Never {
        switch LaunchDecision.make(from: .current()) {
        case .failure(let refusal):
            FileHandle.standardError.write(Data("windletd does not run: \(refusal.reason).\n".utf8))
            // Success, because launchd would otherwise start it again every ten seconds.
            exit(EXIT_SUCCESS)
        case .success(let decision):
            serve(decision)
        }
    }

    private static func serve(_ decision: LaunchDecision) -> Never {
        let names = decision.identifiers
        let logger = Logger(subsystem: names.identifier(of: .service), category: "control")
        logger.notice("Starting (\(BuildProfile.current.title, privacy: .public))")

        let clock = SystemMonotonicClock()
        let host = SystemHost.identity()
        let reader: any FanHardwareReading
        do {
            reader = SMCFanReader(transport: try AppleSMCReadTransport(), model: host.model, clock: clock)
        } catch {
            logger.error("No access to the SMC: \(error.summary, privacy: .public)")
            reader = UnavailableFanReader(error)
        }
        let writer = ControlAuthorization.obtain()
            .flatMap { try? AppleSMCWriteTransport(authorization: $0) }
            .map(SMCFanWriter.init)

        let service = ControlService(
            configuration: ControlService.Configuration(
                source: .service,
                host: host,
                // Without an identifier, records from this and earlier boots look alike. Then a
                // leftover record makes the service check the fans, which is the safe reading.
                bootSession: SystemHost.bootSession() ?? "unknown",
                standingBlockers: decision.blockers,
                supervisedLimit: BuildProfile.current == .supervisedValidation
                    ? Compatibility.supervisedSessionLimit : nil
            ),
            reader: reader,
            writer: writer,
            host: SystemHost(),
            records: FileOwnershipRecords(directory: "/var/db/\(names.identifier(of: .service))"),
            clock: clock,
            awakeClock: SystemAwakeClock(),
            log: { logger.notice("\($0.summary, privacy: .public)") }
        )
        let loop = ServiceLoop(service: service)

        let supervisor = Supervisor(heartbeat: service.heartbeat) { silence in
            logger.fault("The control loop stopped responding \(Int(silence.inSeconds)) s ago. Ending the process.")
            // Not exit(): its cleanup handlers could wait for the very thread that is stuck.
            _exit(EXIT_FAILURE)
        }
        let events = PowerEvents(
            willSleep: {
                await service.prepareForSleep()
                loop.wake()
                await waitForHandover(of: service, atMost: sleepLimit, clock: clock)
            },
            didWake: {
                await service.didWake()
                loop.wake()
            },
            didChange: { loop.wake() }
        )

        let isRelease = BuildProfile.current == .release
        let listeners = [
            (Peer.Role.app, ServiceIdentifiers.Program.app, names.appEndpoint),
            (.commandLine, .commandLine, names.commandLineEndpoint),
        ].compactMap { role, program, endpoint -> ServiceListener? in
            CodeRequirement(team: decision.team, identifier: names.identifier(of: program), isRelease: isRelease)
                .flatMap { ServiceListener(machServiceName: endpoint, role: role, requirement: $0, service: service) }
        }
        guard listeners.count == 2 else {
            logger.fault("The code requirements for clients could not be created")
            exit(EXIT_SUCCESS)
        }

        let stopRequested = OSAllocatedUnfairLock<MonotonicInstant?>(initialState: nil)
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        termination.setEventHandler {
            stopRequested.withLock { $0 = $0 ?? clock.now() }
            Task {
                await service.stop()
                loop.wake()
            }
        }
        termination.activate()

        Task {
            let lastUse = OSAllocatedUnfairLock(initialState: clock.now())
            // Recovery comes first: nobody can connect before a previous owner's fans are dealt with.
            await loop.run {
                listeners.forEach { $0.activate() }
                let now = clock.now()
                if let since = stopRequested.withLock({ $0 }) {
                    return await !service.isHandedOver && now.since(since) < stopLimit
                }
                let isInUse = await !service.isIdle || listeners.contains { $0.activeConnections > 0 }
                if isInUse { lastUse.withLock { $0 = now } }
                return now.since(lastUse.withLock { $0 }) < idleLimit
            }
            let isDone = await service.isHandedOver
            logger.notice("Ending, \(isDone ? "nothing left to return" : "return to macOS NOT confirmed", privacy: .public)")
            // Anything but success makes launchd start a new instance, which picks up the record.
            exit(isDone ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        withExtendedLifetime((supervisor, events, termination, listeners)) { dispatchMain() }
    }

    private static func waitForHandover(of service: ControlService, atMost limit: Duration, clock: any MonotonicClock) async {
        let start = clock.now()
        while await !service.isHandedOver, clock.now().since(start) < limit {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
