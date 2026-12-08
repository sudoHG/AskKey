import Foundation

/// Detection and preflight (ADR 0016): `opencode --version` must print only a
/// dotted version with major version 1, at or above the minimum. Major 2 is
/// added once it passes the tests and a real-client receipt.
extension OpenCodeMCPAdapter {
    /// OpenCode 1.19.6 is the version ADR 0016 verified. Provisional until
    /// the real-client receipt confirms the floor.
    public static let minimumVersion = "1.19.6"

    func detect() throws -> String {
        guard let opencodeExecutable else { throw OpenCodeMCPError.notInstalled }
        let version = try run(opencodeExecutable, ["--version"], environment: openCodeEnvironment,
                              in: homeDirectory)
        var text = String(decoding: version.stdout, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        guard version.status == 0, Self.isSupported(text) else { throw OpenCodeMCPError.unsupportedVersion }
        return text
    }

    /// Exactly `major.minor.patch` in ASCII digits, major 1, at or above
    /// `minimumVersion`.
    static func isSupported(_ text: String) -> Bool {
        guard let version = components(text), let minimum = components(minimumVersion) else { return false }
        return version[0] == minimum[0] && !version.lexicographicallyPrecedes(minimum)
    }

    private static func components(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            !part.isEmpty && part.count <= 9 && part.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
        }) else { return nil }
        return parts.compactMap { Int($0) }
    }
}
