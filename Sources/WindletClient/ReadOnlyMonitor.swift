import WindletCore
import WindletHardware
import WindletService
import WindletXPC

/// Watches this Mac from an ordinary process.
///
/// It is the production control service without a writer, so it reports the same way and has no
/// means to change anything. No session can start in it.
public actor ReadOnlyMonitor {
    private var service: ControlService?

    public init() {}

    /// Reads this Mac now. The first call also looks for its fans and sensors.
    public func read() async -> StatusReport {
        if let service {
            await service.tick()
            return service.board.report()
        }
        let service = Self.makeService()
        self.service = service
        await service.start()
        await service.tick()
        return service.board.report()
    }

    /// Running programs whose name suggests that they control fans.
    public static func possibleFanTools() -> [String] { SystemHost.possibleFanTools() }

    public static func makeService() -> ControlService {
        let host = SystemHost.identity()
        let clock = SystemMonotonicClock()
        let blockers = Compatibility.blockers(
            for: host,
            build: .current,
            isSigned: CodeIdentity.current()?.team != nil
        )
        return ControlService(
            configuration: ControlService.Configuration(
                source: .directReadOnly,
                host: host,
                bootSession: nil,
                standingBlockers: blockers.isEmpty ? [.serviceNotEnabled] : blockers
            ),
            reader: SMCFanReader(transport: ReopeningReadTransport(), model: host.model, clock: clock),
            writer: nil,
            host: SystemHost(),
            records: NoOwnershipRecords(),
            clock: clock,
            awakeClock: SystemAwakeClock()
        )
    }
}

extension XPCServiceClient {
    /// A connection from this program to the fan service it was shipped with.
    ///
    /// Nil in development and unsigned builds. They could not prove who they are, and there is no
    /// weaker check to fall back to.
    public static func forThisProgram(_ program: ServiceIdentifiers.Program) -> XPCServiceClient? {
        guard BuildProfile.current != .development,
              let identity = CodeIdentity.current(),
              let team = identity.team,
              let names = ServiceIdentifiers(program: program, signedAs: identity.identifier),
              let requirement = CodeRequirement(
                  team: team,
                  identifier: names.identifier(of: .service),
                  isRelease: BuildProfile.current == .release
              )
        else { return nil }
        let endpoint = program == .commandLine ? names.commandLineEndpoint : names.appEndpoint
        return XPCServiceClient(machServiceName: endpoint, requirement: requirement)
    }
}
