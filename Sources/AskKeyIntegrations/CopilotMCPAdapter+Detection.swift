import Foundation

/// Finds Copilot CLI and VS Code and checks their versions without launching
/// VS Code (ADR 0016, "Detection and preflight").
extension CopilotMCPAdapter {
    struct Surface {
        /// The CLI that passed preflight, used for Copilot's own check.
        let cli: URL?
        let installation: CopilotInstallation
    }

    /// Either surface is enough. A CLI that is present must pass preflight,
    /// because verification relies on it; without one, at least one VS Code
    /// must be at a supported version.
    func detect() throws -> Surface {
        let vscode = vscodeVersion()
        guard let cli = executableDirectories.map({ $0.appendingPathComponent("copilot") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            guard vscode.found else { throw CopilotMCPError.notInstalled }
            guard let version = vscode.supported else { throw CopilotMCPError.unsupportedVersion }
            return Surface(cli: nil, installation: CopilotInstallation(cliVersion: nil, vscodeVersion: version))
        }
        let version = try preflight(cli)
        return Surface(cli: cli, installation: CopilotInstallation(cliVersion: version, vscodeVersion: vscode.supported))
    }

    /// `copilot --version` must parse at a supported version, and `mcp get`
    /// and `mcp list` must offer `--json`. None of these needs a sign-in.
    func preflight(_ cli: URL) throws -> String {
        let reported = try run(cli, ["--version"])
        guard reported.status == 0,
              let version = Self.cliVersion(in: String(decoding: reported.stdout, as: UTF8.self)),
              Self.isSupported(version, minimum: Self.minimumCLIVersion) else {
            throw CopilotMCPError.unsupportedVersion
        }
        for command in ["get", "list"] {
            let help = try run(cli, ["mcp", command, "--help"])
            let text = String(decoding: help.stdout, as: UTF8.self)
            guard help.status == 0, text.contains("Usage: copilot mcp \(command) "), text.contains("--json") else {
                throw CopilotMCPError.unsupportedVersion
            }
        }
        return version
    }

    /// The first line of `copilot --version`. The bundled binary prints
    /// `GitHub Copilot CLI 1.0.122.` and then an update hint; a package the
    /// CLI updated itself to prints the line without the final period.
    static func cliVersion(in output: String) -> String? {
        guard let line = output.split(separator: "\n", omittingEmptySubsequences: false).first,
              line.range(of: #"^GitHub Copilot CLI [0-9]+\.[0-9]+\.[0-9]+\.?$"#, options: .regularExpression) != nil
        else { return nil }
        let version = line.dropFirst("GitHub Copilot CLI ".count)
        return String(version.hasSuffix(".") ? version.dropLast() : version)
    }

    /// The same major version as the minimum, and at or above it.
    static func isSupported(_ version: String, minimum: String) -> Bool {
        guard version.split(separator: ".").first == minimum.split(separator: ".").first else { return false }
        return version.compare(minimum, options: .numeric) != .orderedAscending
    }

    /// Whether any VS Code bundle exists, and the newest supported version.
    func vscodeVersion() -> (found: Bool, supported: String?) {
        var found = false
        var newest: String?
        for directory in applicationDirectories {
            for (name, insiders) in [("Visual Studio Code.app", false), ("Visual Studio Code - Insiders.app", true)] {
                let bundle = directory.appendingPathComponent(name, isDirectory: true)
                guard FileManager.default.fileExists(atPath: bundle.path) else { continue }
                found = true
                guard let version = Self.bundleVersion(bundle, insiders: insiders),
                      Self.isSupported(version, minimum: Self.minimumVSCodeVersion) else { continue }
                if newest.map({ version.compare($0, options: .numeric) == .orderedDescending }) ?? true {
                    newest = version
                }
            }
        }
        return (found, newest)
    }

    /// `CFBundleShortVersionString` from the bundle's `Info.plist`: a dotted
    /// version, with `-insider` accepted only for the Insiders bundle.
    static func bundleVersion(_ bundle: URL, insiders: Bool) -> String? {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let file = try? ClientConfigFileIO.readRegularFile(plist, maximumBytes: 1_048_576),
              let info = try? PropertyListSerialization.propertyList(from: file.bytes, format: nil) as? [String: Any],
              var version = info["CFBundleShortVersionString"] as? String else { return nil }
        if insiders, version.hasSuffix("-insider") { version.removeLast("-insider".count) }
        guard version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return version
    }
}
