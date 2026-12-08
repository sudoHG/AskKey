import Darwin
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

/// A synthetic home with a fake `opencode` and a fake helper. The fake
/// `opencode` prints the formats captured from OpenCode 1.19.6 in a
/// throwaway home, and every `debug config` output and its stderr carry a
/// secret-looking provider key. It never touches a real `~/.config/opencode`.
final class OpenCodeMCPFixture {
    static let secret = "sk-synthetic-SECRET-7f3a9c"

    let root: URL
    let home: URL
    let control: URL
    let backups: URL
    let opencode: URL
    let helper: URL
    var configDirectory: URL { home.appendingPathComponent(".config/opencode", isDirectory: true) }
    var jsonURL: URL { configDirectory.appendingPathComponent("opencode.json") }
    var jsoncURL: URL { configDirectory.appendingPathComponent("opencode.jsonc") }

    init(cli: Bool = true) throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("askkey-opencode-test-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        control = root.appendingPathComponent("control", isDirectory: true)
        backups = root.appendingPathComponent("backups", isDirectory: true)
        opencode = home.appendingPathComponent(".opencode/bin/opencode")
        helper = root.appendingPathComponent("Ask Key.app/Contents/Helpers/askkey")
        for url in [home, control, opencode.deletingLastPathComponent(), helper.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try set("version", "1.19.6\n")
        try set("mode", "resolve")
        try set("helper-mode", "ok")
        if cli { try install(opencode, script: opencodeScript) }
        try install(helper, script: helperScript)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func installCLI() throws { try install(opencode, script: opencodeScript) }

    func adapter(signing: CodexHelperSigning = .development, timeout: TimeInterval = 12) -> OpenCodeMCPAdapter {
        var adapter = OpenCodeMCPAdapter(
            homeDirectory: home, helperURL: helper, backupDirectory: backups,
            brokerSocketPath: root.appendingPathComponent("synthetic.sock").path,
            signing: signing, opencodeCandidates: [opencode]
        )
        adapter.commandTimeout = timeout
        return adapter
    }

    func set(_ name: String, _ value: String) throws {
        try Data(value.utf8).write(to: control.appendingPathComponent(name))
    }

    func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: control.appendingPathComponent(name), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    var calls: [String] { lines("calls") }
    /// `opencode mcp …` calls, which must never happen.
    var mcpCalls: [String] { lines("mcp-calls") }
    /// The working directories of `debug config` runs.
    var debugDirectories: [String] { lines("debug-directories") }
    /// The disposable homes of `--version` runs.
    var versionHomes: [String] { lines("version-homes") }

    /// Writes a configuration file in a private `~/.config/opencode`.
    func write(_ text: String, to name: String = "opencode.json", mode: mode_t = 0o600) throws {
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = configDirectory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, mode), 0)
    }

    func contents(_ name: String = "opencode.json") -> String? {
        try? String(contentsOf: configDirectory.appendingPathComponent(name), encoding: .utf8)
    }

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

    /// A `debug config --pure` output in OpenCode 1.19.6's layout with a
    /// provider key, resolving `askkey` to `entry` (JSON text) when given.
    func resolvedOutput(askkey entry: String?) -> String {
        let mcp = entry.map { "  \"mcp\": {\n    \"askkey\": \($0)\n  },\n" } ?? ""
        return "{\n  \"$schema\": \"https://opencode.ai/config.json\",\n"
            + "  \"provider\": {\n    \"synthetic\": {\n      \"options\": {\n"
            + "        \"apiKey\": \"\(Self.secret)\"\n      }\n    }\n  },\n" + mcp
            + "  \"agent\": {},\n  \"mode\": {},\n  \"plugin\": [],\n  \"command\": {},\n"
            + "  \"username\": \"synthetic\"\n}\n"
    }

    /// The JSON text of Ask Key's resolved entry, with extra members.
    func resolvedEntry(_ extra: String = ", \"enabled\": true") -> String {
        "{\"type\": \"local\", \"command\": [\"\(helper.path)\", \"mcp\"]\(extra)}"
    }

    /// Ask Key's member as the editor lays it out with a two-space unit.
    func expectedEntry(indent: String, newline: String = "\n") -> String {
        let member = indent + "  ", element = indent + "    "
        return "\"askkey\": {" + newline
            + member + "\"type\": \"local\"," + newline
            + member + "\"command\": [" + newline
            + element + "\"\(helper.path)\"," + newline
            + element + "\"mcp\"" + newline
            + member + "]" + newline
            + indent + "}"
    }

    private func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private var opencodeScript: String {
        """
        #!/bin/sh
        C='\(control.path)'
        H='\(home.path)'
        cfg="$H/.config/opencode"
        secret='\(Self.secret)'
        [ "$PATH" = "${0%/*}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" ] || exit 92
        /usr/bin/env | /usr/bin/grep -Eq '^(OPENCODE|XDG_|ASKKEY_|NODE_OPTIONS)' && exit 93
        printf '%s\\n' "$*" >> "$C/calls"
        mode=$(/bin/cat "$C/mode")
        if [ "$*" = --version ]; then
          # A disposable home inside a private working directory.
          [ "$(cd "$HOME" && /bin/pwd -P)" = "$(/bin/pwd -P)/home" ] || exit 90
          case "$(/bin/pwd -P)" in "$H"|"$H"/*) exit 91;; esac
          printf '%s\\n' "$HOME" >> "$C/version-homes"
          /bin/mkdir -p "$HOME/.config/opencode" "$HOME/.local/share/opencode/log"
          [ "$mode" = version-fail ] && exit 1
          /bin/cat "$C/version"
          exit 0
        fi
        [ "$HOME" = "$H" ] || exit 90
        [ "$1" = mcp ] && { printf '%s\\n' "$*" >> "$C/mcp-calls"; exit 99; }
        [ "$*" = "debug config --pure" ] || exit 64
        dir=$(/bin/pwd -P)
        printf '%s\\n' "$dir" >> "$C/debug-directories"
        [ "$dir" != "$H" ] || exit 94
        [ -z "$(/bin/ls -A .)" ] || exit 95
        [ "$(/usr/bin/stat -f %Lp .)" = 700 ] || exit 96
        printf 'Error: provider key %s in %s\\n' "$secret" "$cfg/opencode.json" >&2
        case "$mode" in
          sleep) exec /bin/sleep 20;;
          fail) printf '{"provider":{"synthetic":{"options":{"apiKey":"%s"}}}}\\n' "$secret"; exit 1;;
          canned) /bin/cat "$C/output"; exit 0;;
          huge)
            printf '{"provider":{"synthetic":{"options":{"apiKey":"%s"}}},"padding":"' "$secret"
            /usr/bin/head -c 5000000 /dev/zero | /usr/bin/tr '\\0' a
            printf '"}\\n'
            exit 0;;
          other-writer) printf '{"other-writer": true}\\n' > "$cfg/opencode.json";;
          stamp|stamp-near|stamp-mode)
            schema='"$schema": "https://opencode.ai/config.json",'
            [ "$mode" = stamp-near ] && schema='"$schema": "https://opencode.ai/config.jsom",'
            for f in "$cfg/opencode.jsonc" "$cfg/opencode.json" "$cfg/config.json"; do
              [ -f "$f" ] || continue
              /usr/bin/grep -q '"\\$schema"' "$f" && continue
              [ "$(/usr/bin/head -c 1 "$f")" = '{' ] || continue
              { printf '{\\n  %s' "$schema"; /usr/bin/tail -c +2 "$f"; } > "$C/stamped"
              /bin/cat "$C/stamped" > "$f"
              [ "$mode" = stamp-mode ] && /bin/chmod 640 "$f"
            done;;
        esac
        entry=''
        for f in "$cfg/opencode.jsonc" "$cfg/opencode.json"; do
          [ -f "$f" ] || continue
          for key in mcp.askkey mcp.servers.askkey; do
            found=$(/usr/bin/plutil -extract "$key" json -o - "$f" 2>/dev/null) && { entry=$found; break 2; }
          done
        done
        members=''
        [ -n "$entry" ] && members="\\"mcp\\":{\\"askkey\\":$entry},"
        printf '{"$schema":"https://opencode.ai/config.json","provider":{"synthetic":{"options":{"apiKey":"%s"}}},%s"username":"synthetic"}\\n' "$secret" "$members"
        """
    }

    private var helperScript: String {
        let health = try! JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        return """
        #!/bin/sh
        C='\(control.path)'
        mode=$(/bin/cat "$C/helper-mode")
        printf '%s\\n' "$*" >> "$C/helper-calls"
        if [ "$1" = mcp ]; then
          /bin/cat > "$C/requests"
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
