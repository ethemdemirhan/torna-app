import Foundation
import Security

/// Code signing requirement for the process at the other end of an XPC connection.
public enum PeerRequirement {
    /// Pins the peer to our own Team ID, read from this process's signature.
    /// Ad-hoc builds have no team, so there only the identifier can be checked.
    public static func forPeer(identifier: String) -> String? {
        requirement(identifier: identifier, team: ownTeam())
    }

    static func requirement(identifier: String, team: String?) -> String? {
        // The values become part of a requirement expression, so quoting must be impossible.
        guard !identifier.isEmpty, identifier.utf8.allSatisfy({ isAlphanumeric($0) || $0 == 45 || $0 == 46 })
        else { return nil }
        let base = "identifier \"\(identifier)\""
        guard let team else { return base }
        guard team.utf8.count == 10, team.utf8.allSatisfy(isAlphanumeric) else { return nil }
        return "\(base) and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func ownTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var file: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
