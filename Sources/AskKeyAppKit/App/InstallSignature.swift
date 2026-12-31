import Foundation
import Security

enum InstallSignature {
    static func isValid(_ bundle: URL, policy: InstallOffer.SignaturePolicy) -> Bool {
        var process: SecCode?
        var running: SecStaticCode?
        var requirement: SecRequirement?
        var candidate: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecCodeCopySelf([], &process) == errSecSuccess, let process,
              SecCodeCopyStaticCode(process, [], &running) == errSecSuccess, let running,
              SecCodeCopyDesignatedRequirement(running, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &candidate) == errSecSuccess, let candidate,
              SecStaticCodeCheckValidity(candidate, flags, requirement) == errSecSuccess,
              let original = signingInfo(running), let checked = signingInfo(candidate),
              let team = original[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              checked[kSecCodeInfoTeamIdentifier as String] as? String == team else { return false }
        if policy == .sameApp { return true }
        // A different signed build can carry the same product version.
        guard let identity = original[kSecCodeInfoUnique as String] as? Data else { return false }
        return checked[kSecCodeInfoUnique as String] as? Data == identity
    }

    private static func signingInfo(_ code: SecStaticCode) -> [String: Any]? {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }
}
