import Darwin
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

/// A synthetic home with a fake `agy`, a fake helper and optional app
/// bundles. The fake `agy` prints the formats captured from agy 1.5.26 in a
/// throwaway home and never touches a real `~/.gemini`.
final class AntigravityMCPFixture {
    let root: URL
    let home: URL
    let control: URL
    let applications: URL
    let backups: URL
    let agy: URL
    let helper: URL
    var configURL: URL { home.appendingPathComponent(".gemini/config/mcp_config.json") }

    init(cli: Bool = true) throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("askkey-antigravity-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        control = root.appendingPathComponent("control", isDirectory: true)
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        backups = root.appendingPathComponent("backups", isDirectory: true)
        agy = home.appendingPathComponent(".local/bin/agy")
        helper = root.appendingPathComponent("Ask Key.app/Contents/Helpers/askkey")
        for url in [home, control, applications, agy.deletingLastPathComponent(), helper.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try set("version", "1.5.25\n")
        try set("agy-mode", "ok")
        try set("helper-mode", "ok")
        if cli { try installCLI() }
        try install(helper, script: helperScript)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func adapter(signing: CodexHelperSigning = .development, timeout: TimeInterval = 12) -> AntigravityMCPAdapter {
        var adapter = AntigravityMCPAdapter(
            homeDirectory: home, helperURL: helper, backupDirectory: backups,
            brokerSocketPath: root.appendingPathComponent("synthetic.sock").path,
            signing: signing, agyCandidates: [agy], applicationDirectories: [applications]
        )
        adapter.commandTimeout = timeout
        return adapter
    }

    func set(_ name: String, _ value: String) throws {
        try Data(value.utf8).write(to: control.appendingPathComponent(name))
    }

    func read(_ name: String) -> String? {
        try? String(contentsOf: control.appendingPathComponent(name), encoding: .utf8)
    }

    func lines(_ name: String) -> [String] {
        (read(name) ?? "").split(separator: "\n").map(String.init)
    }

    var agyCalls: [String] { lines("agy-calls") }
    /// `agy mcp add|remove|enable|disable` calls, which must never happen.
    var agyMutations: [String] { lines("mutations") }

    /// Writes the configuration file in a private `~/.gemini/config`.
    func writeConfig(_ text: String, mode: mode_t = 0o600) throws {
        try writeConfig(Data(text.utf8), mode: mode)
    }

    func writeConfig(_ bytes: Data, mode: mode_t = 0o600) throws {
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try bytes.write(to: configURL)
        XCTAssertEqual(chmod(configURL.path, mode), 0)
    }

    var configBytes: Data? { try? Data(contentsOf: configURL) }
    var config: String? { configBytes.map { String(decoding: $0, as: UTF8.self) } }

    func mode(of url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : nil
    }

    func inode(of url: URL) -> ino_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_ino : nil
    }

    var backupFiles: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bak" }
    }

    /// An app bundle with `CFBundleShortVersionString`, or with no version
    /// key when `version` is nil.
    func installApp(_ name: String, version: String?, in directory: URL? = nil) throws {
        let contents = (directory ?? applications).appendingPathComponent("\(name)/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleName": name, "CFBundleIdentifier": "com.example.synthetic"]
        if let version { info["CFBundleShortVersionString"] = version }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// Ask Key's member as the editor lays it out with a two-space unit.
    func expectedEntry(indent: String, newline: String = "\n") -> String {
        let member = indent + "  ", element = indent + "    "
        return "\"askkey\": {" + newline
            + member + "\"command\": \"\(helper.path)\"," + newline
            + member + "\"args\": [" + newline
            + element + "\"mcp\"" + newline
            + member + "]" + newline
            + indent + "}"
    }

    func installCLI() throws { try install(agy, script: agyScript) }

    /// Variables the fake `agy` refuses to inherit. `AntigravityMCPTestCase`
    /// seeds them in the test process, so a leak into agy's environment fails.
    static let refusedVariables = ["GEMINI_API_KEY", "GOOGLE_API_KEY", "NODE_OPTIONS", "ASKKEY_DEBUG_RUN_DIRECTORY"]

    private func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private var agyScript: String {
        """
        #!/bin/sh
        C='\(control.path)'
        config='\(configURL.path)'
        [ "$HOME" = '\(home.path)' ] || exit 90
        [ "$(/bin/pwd -P)" = '\(home.path)' ] || exit 91
        [ "$PATH" = /usr/bin:/bin ] || exit 92
        [ -z "\(Self.refusedVariables.map { "$" + $0 }.joined())" ] || exit 93
        printf '%s\\n' "$*" >> "$C/agy-calls"
        mode=$(cat "$C/agy-mode")
        if [ "$1" = --version ]; then
          [ "$mode" = version-fail ] && exit 1
          cat "$C/version"
          exit 0
        fi
        [ "$1" = mcp ] || exit 64
        case "$2" in add|remove|enable|disable) printf '%s\\n' "$2" >> "$C/mutations"; exit 99;; esac
        [ "$2" = list ] || exit 64
        if [ "$3" = --help ]; then
          [ "$mode" = no-list ] && { printf 'Error: unknown subcommand "list"\\n' >&2; exit 1; }
          printf 'Usage: agy mcp list [flags]\\n\\nList all configured MCP servers\\n\\nFlags:\\n  -h      Show help\\n  --help  Show help\\n'
          exit 0
        fi
        [ "$#" -eq 2 ] || exit 64
        case "$mode" in
          list-sleep) exec /bin/sleep 20;;
          list-fail) printf 'Error: synthetic\\n' >&2; exit 1;;
          list-file) cat "$C/list-output"; exit 0;;
          list-other-writer)
            printf '{"other-writer": true}\\n' > "$config"
            printf 'No MCP servers configured.\\n'
            exit 0;;
        esac
        [ -f "$config" ] || { printf 'No MCP servers configured.\\n'; exit 0; }
        command=$(/usr/bin/plutil -extract mcpServers.askkey.command raw -o - "$config" 2>/dev/null) || {
          printf 'No MCP servers configured.\\n'; exit 0; }
        argument=$(/usr/bin/plutil -extract mcpServers.askkey.args.0 raw -o - "$config" 2>/dev/null)
        status=enabled
        [ "$(/usr/bin/plutil -extract mcpServers.askkey.disabled raw -o - "$config" 2>/dev/null)" = true ] && status=disabled
        printf '%-8s%-7s%-10s%s\\n' NAME TYPE STATUS COMMAND/URL
        printf '%-8s%-7s%-10s%s\\n' askkey stdio "$status" "$command${argument:+ $argument}"
        printf '%-8s%-7s%-10s%s\\n' other stdio enabled /usr/bin/true
        """
    }

    private var helperScript: String {
        let health = try! JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        return """
        #!/bin/sh
        C='\(control.path)'
        mode=$(cat "$C/helper-mode")
        printf '%s\\n' "$*" >> "$C/helper-calls"
        if [ "$1" = mcp ]; then
          cat > "$C/requests"
          [ "$mode" = malformed ] && { printf '{}\\n'; exit 0; }
          printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","serverInfo":{"name":"askkey","version":"\(AskKeyVersion.current)"}}}'
          printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"list_credentials"},{"name":"run"}]}}'
          exit 0
        fi
        if [ "$1" = health ]; then
          [ "$mode" = unhealthy ] && exit 1
          printf '%s\\n' '\(String(decoding: health, as: UTF8.self))'
          exit 0
        fi
        exit 64
        """
    }
}

/// Seeds synthetic values for the variables the fake `agy` refuses, so the
/// adapter's fixed environment is what keeps them out, and restores them.
class AntigravityMCPTestCase: XCTestCase {
    private var original: [String: String?] = [:]

    override func setUp() {
        super.setUp()
        for key in AntigravityMCPFixture.refusedVariables {
            original[key] = ProcessInfo.processInfo.environment[key]
            setenv(key, "synthetic-sentinel", 1)
        }
    }

    override func tearDown() {
        for (key, value) in original {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        original = [:]
        super.tearDown()
    }
}
