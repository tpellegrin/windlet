/// Every name the parts of Windlet use to find and recognize each other.
///
/// All of them follow from one prefix, which is chosen when the app is packaged. Each program
/// derives the prefix from its own code signature, so nothing has to be configured at runtime.
public struct ServiceIdentifiers: Hashable, Sendable {
    public enum Program: Sendable {
        case app
        case commandLine
        case service

        var suffix: String {
            switch self {
            case .app: ""
            case .commandLine: ".cli"
            case .service: ".service"
            }
        }
    }

    public let prefix: String

    /// Returns nil unless `prefix` looks like a bundle identifier. It ends up in code requirements
    /// and file names, so nothing else is let through.
    public init?(prefix: String) {
        let parts = prefix.split(separator: ".", omittingEmptySubsequences: false)
        let isValid = prefix.utf8.count <= 100 && parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                    || byte == 0x2D
            }
        }
        guard isValid else { return nil }
        self.prefix = prefix
    }

    /// Works out the prefix from the identifier `program` is signed with.
    public init?(program: Program, signedAs identifier: String) {
        guard identifier.hasSuffix(program.suffix) else { return nil }
        self.init(prefix: String(identifier.dropLast(program.suffix.count)))
    }

    public func identifier(of program: Program) -> String { prefix + program.suffix }

    /// Each role has a Mach service of its own. Which one a connection arrived on, together with
    /// that listener's code requirement, decides what the client may do.
    public var appEndpoint: String { identifier(of: .service) + ".app" }
    public var commandLineEndpoint: String { identifier(of: .service) + ".cli" }

    /// The launchd job, inside the app bundle.
    public var propertyList: String { identifier(of: .service) + ".plist" }
}
