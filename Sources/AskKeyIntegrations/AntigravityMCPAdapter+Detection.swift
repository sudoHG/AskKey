import Foundation

/// Detection and preflight (ADR 0016). With `agy`, its own output decides:
/// `agy --version` must print only a dotted version and `agy mcp list --help`
/// must succeed. Without it, a supported app bundle's `Info.plist` version
/// does. Bundles are read, never launched.
extension AntigravityMCPAdapter {
    struct Surface: Sendable {
        let name: String
        /// Provisional until the real-client receipt confirms the floor.
        let minimumVersion: [Int]
    }

    /// `agy` 1.5.25 is the version ADR 0016 verified.
    static let cli = Surface(name: "agy", minimumVersion: [1, 5, 25])
    /// Antigravity 2.0 (the app) and the Antigravity IDE, whose version
    /// numbering restarted at 2.0.1 when it became a separate product.
    static let apps = [
        Surface(name: "Antigravity.app", minimumVersion: [2, 0, 0]),
        Surface(name: "Antigravity IDE.app", minimumVersion: [2, 0, 1]),
    ]
    static let versionKey = "CFBundleShortVersionString"

    struct Detection: Sendable {
        let installation: AntigravityInstallation
        /// The `agy` that passed preflight, used for this operation's checks.
        let agy: URL?
    }

    func detect() throws -> Detection {
        let apps = Self.apps.flatMap { surface in
            applicationDirectories.compactMap { appVersion(surface, in: $0) }
        }
        guard let agy = agyCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            guard !apps.isEmpty else { throw AntigravityMCPError.notInstalled }
            let supported = apps.compactMap(\.supported)
            guard !supported.isEmpty else { throw AntigravityMCPError.unsupportedVersion }
            return Detection(installation: .init(cliVersion: nil, apps: supported), agy: nil)
        }
        let version = try run(agy, ["--version"])
        var text = String(decoding: version.stdout, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        guard version.status == 0, Self.isSupported(text, minimum: Self.cli.minimumVersion) else {
            throw AntigravityMCPError.unsupportedVersion
        }
        let help = try run(agy, ["mcp", "list", "--help"])
        guard help.status == 0, String(decoding: help.stdout, as: UTF8.self).contains("agy mcp list") else {
            throw AntigravityMCPError.unsupportedCLI
        }
        return Detection(installation: .init(cliVersion: text, apps: apps.compactMap(\.supported)), agy: agy)
    }

    private struct FoundApp {
        let supported: AntigravityInstallation.App?
    }

    /// Nil when the bundle is absent; an unsupported app when its version is
    /// unreadable, malformed or outside the supported range.
    private func appVersion(_ surface: Surface, in directory: URL) -> FoundApp? {
        let bundle = directory.appendingPathComponent(surface.name, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let file = try? ClientConfigFileIO.readRegularFile(plist, maximumBytes: 1_048_576),
              let info = try? PropertyListSerialization.propertyList(from: file.bytes, format: nil)
                as? [String: Any],
              let version = info[Self.versionKey] as? String,
              Self.isSupported(version, minimum: surface.minimumVersion) else {
            return FoundApp(supported: nil)
        }
        return FoundApp(supported: .init(name: surface.name, version: version))
    }

    /// Exactly `major.minor.patch` in ASCII digits, with the minimum's major
    /// version and at or above the minimum.
    static func isSupported(_ text: String, minimum: [Int]) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy(\.isASCIIDigit) }) else {
            return false
        }
        let version = parts.compactMap { Int($0) }
        return version.count == 3 && version[0] == minimum[0]
            && !version.lexicographicallyPrecedes(minimum)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
