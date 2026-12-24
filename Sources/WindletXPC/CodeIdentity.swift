import Foundation
import Security

/// Who a running program is, according to its code signature.
public struct CodeIdentity: Hashable, Sendable {
    public let identifier: String
    /// Apple's identifier for the developer team. Nil for unsigned and ad-hoc signed code.
    public let team: String?

    public init(identifier: String, team: String?) {
        self.identifier = identifier
        self.team = team
    }

    /// The identity of this process. The team is reported only if the signature is intact and
    /// leads back to Apple, so a self-made certificate cannot claim one.
    public static func current() -> CodeIdentity? {
        var dynamicCode: SecCode?
        guard SecCodeCopySelf([], &dynamicCode) == errSecSuccess, let dynamicCode else { return nil }
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamicCode, [], &code) == errSecSuccess, let code else { return nil }

        var result: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &result) == errSecSuccess,
              let information = result as? [CFString: Any],
              let identifier = information[kSecCodeInfoIdentifier] as? String
        else { return nil }

        guard let team = information[kSecCodeInfoTeamIdentifier] as? String,
              let requirement = CodeRequirement(team: team, identifier: identifier, isRelease: false),
              let compiled = requirement.compiled(),
              SecCodeCheckValidity(dynamicCode, [], compiled) == errSecSuccess
        else { return CodeIdentity(identifier: identifier, team: nil) }
        return CodeIdentity(identifier: identifier, team: team)
    }
}

/// What the other side of a connection must be signed as. There is no way to express "anyone".
public struct CodeRequirement: Hashable, Sendable {
    public let text: String

    /// Requires a certificate issued by Apple to `team` and exactly this signing identifier.
    ///
    /// - Parameter isRelease: also requires a Developer ID certificate, which is what notarized
    ///   software distributed outside the App Store carries, and rejects debuggable programs.
    public init?(team: String, identifier: String, isRelease: Bool) {
        let isTeam = team.utf8.count == 10 && team.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)
        }
        guard isTeam, ServiceIdentifiers(prefix: identifier) != nil else { return nil }
        var clauses = [
            "anchor apple generic",
            "identifier \"\(identifier)\"",
            "certificate leaf[subject.OU] = \"\(team)\"",
        ]
        if isRelease {
            clauses += [
                "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
                "certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
                "!(entitlement[\"com.apple.security.get-task-allow\"] exists)",
            ]
        }
        text = clauses.joined(separator: " and ")
    }

    /// For tests, which have no developer certificate to refer to.
    init(uncheckedText: String) {
        text = uncheckedText
    }

    /// Nil if the system cannot parse the text. A malformed requirement must never reach XPC,
    /// which answers it with an exception.
    func compiled() -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }
}
