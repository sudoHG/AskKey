import CryptoKit
import Foundation

/// File evidence only. No capability, trust, process or Broker probes.
/// Keep fingerprints in memory so a check can outlast a refresh without
/// retaining the user's configuration.
package struct ClientSettingsReader {
    private let home: URL
    private let helper: URL
    private var disabledCodexHooks = Set<String>()
    package private(set) var fingerprints: [Data?] = []
    package private(set) var backsUpSettings = false

    package init(home: URL, helper: URL) {
        self.home = home
        self.helper = helper
    }

    private mutating func record(_ bytes: Data?) {
        fingerprints.append(bytes.map { Data(SHA256.hash(data: $0)) })
    }

    private mutating func read(
        _ url: URL, maximumBytes: Int = CodexUserMCPAdapter.maximumConfigBytes, recording: Bool = true
    ) throws -> Data? {
        try CodexHookDirectorySafety.inspect(url.deletingLastPathComponent(), error: ClientConfigFileIO.Failure.unsafe)
        do {
            let file = try ClientConfigFileIO.readRegularFile(url, maximumBytes: maximumBytes)
            guard file.mode & 0o400 != 0 else { throw ClientConfigFileIO.Failure.unsafe }
            if recording { record(file.bytes) }
            return file.bytes
        } catch ClientConfigFileIO.Failure.notFound {
            record(nil)
            return nil
        }
    }

    /// True for a matching entry, false for an absent one. An unsafe,
    /// disabled, ambiguous or foreign entry must never look absent.
    package mutating func commandClient(_ client: CommandDiscoveryClient) throws -> Bool {
        let present: Bool
        switch client {
        case .claude:
            present = try claude()
        case .cursor:
            present = try cursor()
        case .grok:
            present = try toml(home.appendingPathComponent(".grok/config.toml"), grok: true)
        case .copilot:
            let adapter = CopilotMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                            brokerSocketPath: "")
            let file = try adapter.readFile()
            record(file.snapshot?.bytes)
            if let settings = try read(adapter.settingsURL), try CopilotMCPAdapter.isDisabled(in: settings) {
                throw CopilotMCPError.disabledEntry
            }
            guard file.entry != .different else { throw CopilotMCPError.conflictingEntry }
            present = file.entry == .matching
        case .antigravity:
            let adapter = AntigravityMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                                brokerSocketPath: "")
            let file = try adapter.writer.read()
            record(file?.bytes)
            switch try adapter.entry.state(of: file?.bytes) {
            case .matching: present = true
            case .absent: present = false
            default: throw AntigravityMCPError.conflictingEntry
            }
        }
        // Claude's CLI owns the MCP change. Only the hook writer takes
        // a file backup in that integration.
        backsUpSettings = client != .claude && !present && fingerprints[0] != nil
        let plan = try client.configuration(home: home, helper: helper, backupDirectory: home).preview()
        record(plan.before)
        if plan.changed && plan.before != nil { backsUpSettings = true }
        if present && plan.changed { throw CommandDiscoveryHookConfigurationError.customHookMismatch }
        return present
    }

    package mutating func codex() throws -> Bool {
        let present = try toml(CodexUserMCP.userConfigURL(home: home), grok: false)
        let hook = CodexDiscoveryHookConfiguration(hooksURL: home.appendingPathComponent(".codex/hooks.json"),
                                                   backupDirectory: home)
        let snapshot = try hook.readHooksSnapshot()
        record(snapshot?.bytes)
        let matches = try hook.matchingHookGroups(in: hook.parseDocument(snapshot?.bytes ?? Data()))
        try hook.validateOwnHook(matches)
        let complete = matches.count == CodexDiscoveryHookConfiguration.expectedEvents.count
            && matches.allSatisfy { !$0.legacy }
        backsUpSettings = (!present && fingerprints[0] != nil) || (!complete && snapshot != nil)
        if present && !complete { throw CodexDiscoveryHookConfigurationError.customHookMismatch }
        for match in matches {
            let event = match.eventName == "PreToolUse" ? "pre_tool_use" : "post_tool_use"
            if disabledCodexHooks.contains("\(hook.hooksURL.path):\(event):\(match.index):0") {
                throw CodexDiscoveryHookConfigurationError.customHookMismatch
            }
        }
        return present
    }

    package mutating func openCode() throws -> Bool {
        let files = OpenCodeConfigFiles(directory: home.appendingPathComponent(".config/opencode"),
                                        backupDirectory: home)
        let entry = OpenCodeMCPEntry(helperPath: helper.path)
        let json = try files.json.read()
        let jsonc = try files.jsonc.read()
        let legacy = try files.legacy.read()
        record(json?.bytes)
        record(jsonc?.bytes)
        record(legacy?.bytes)
        guard try entry.inspect(legacy?.bytes).state == .absent else { throw OpenCodeMCPError.conflictingEntry }
        let target = try files.target(jsonSnapshot: json, jsoncSnapshot: jsonc)
        backsUpSettings = target.snapshot != nil
        switch try entry.inspect(target.snapshot?.bytes).state {
        case .matching: return true
        case .absent: return false
        default: throw OpenCodeMCPError.conflictingEntry
        }
    }

    private mutating func cursor() throws -> Bool {
        let adapter = CursorUserMCPAdapter(homeDirectory: home, backupDirectory: home, helperURL: helper,
                                           brokerSocketPath: "")
        guard let bytes = try read(adapter.userConfigURL) else { return false }
        // Reject duplicate members before Foundation can collapse them.
        _ = try JSONCDocument(bytes, syntax: .json)
        let object = try adapter.decodeObject(bytes)
        guard let servers = object["mcpServers"] as? [String: Any], let member = servers["askkey"] else {
            return false
        }
        guard (member as? [String: Any])?.count == 2, adapter.configuredAskKeyMatches(in: object) else {
            throw CursorMCPError.invalidJSON
        }
        return true
    }

    private mutating func claude() throws -> Bool {
        // Claude Code keeps its history of every project in this file and
        // rewrites it all the time: allow for its size, and fingerprint only
        // what decides about Ask Key's entry.
        guard let bytes = try read(home.appendingPathComponent(".claude.json"), maximumBytes: 32 * 1_048_576,
                                   recording: false) else { return false }
        let document = try JSONCDocument(bytes, syntax: .json)
        guard case .object = document.root.kind else { throw ClaudeCodeMCPError.unreadableConfiguration }
        let local = document.value(at: ["projects", home.path, "mcpServers", "askkey"])
        let entries = [document.value(at: ["mcpServers"]), document.value(at: ["disabledMcpServers"]), local]
        record(Data(String(describing: entries).utf8))
        if local != nil {
            throw ClaudeCodeMCPError.conflictingScope
        }
        if let disabled = document.value(at: ["disabledMcpServers"]) {
            guard case .array(let names) = disabled, !names.contains(.string("askkey")) else {
                throw ClaudeCodeMCPError.conflictingEntry
            }
        }
        guard let servers = document.value(at: ["mcpServers"]) else { return false }
        guard case .object = servers else { throw ClaudeCodeMCPError.unreadableConfiguration }
        guard let entry = servers["askkey"] else { return false }
        guard case .object(let members) = entry,
              members.count == 3, entry["type"] == .string("stdio"),
              entry["command"] == .string(helper.path), entry["args"] == .array([.string("mcp")]) else {
            throw ClaudeCodeMCPError.conflictingEntry
        }
        return true
    }

    private mutating func toml(_ url: URL, grok: Bool) throws -> Bool {
        guard let bytes = try read(url) else { return false }
        guard let text = String(data: bytes, encoding: .utf8) else { throw CodexUserMCPError.illegalConfig }
        if grok { _ = try GrokUserTOML.parse(text) }
        guard try CodexAskKeyTOML.hasServer(in: text, named: "askkey") else { return false }
        guard let entry = try CodexAskKeyTOML.askKey(in: text), !entry.inline, entry.enabled,
              entry.command == helper.path, entry.args == ["mcp"] else { throw CodexUserMCPError.illegalConfig }
        if grok && GrokUserTOML.askKeyTransport(in: text) != .stdio(command: helper.path, args: ["mcp"]) {
            throw GrokCLIAdapterError.invalidConfig
        }
        for section in try CodexAskKeyTOML.sections(in: text) {
            let path = section.name?.parts ?? []
            let server = section.name?.isAskKey == true
            if server && path.count != 2 { throw CodexUserMCPError.illegalConfig }
            for line in CodexAskKeyTOML.lines(of: section.body, newline: section.newline) {
                let code = CodexAskKeyTOML.codePortion(line)
                guard let key = CodexAskKeyTOML.keyName(code) else { continue }
                if server && !["command", "args", "enabled"].contains(key) {
                    throw CodexUserMCPError.illegalConfig
                }
                if !grok, path == ["features"], key == "hooks", try CodexAskKeyTOML.scalarValue(code) == "false" {
                    throw CodexUserMCPError.illegalConfig
                }
                if !grok, path.count == 3, path.starts(with: ["hooks", "state"]), key == "enabled",
                   try CodexAskKeyTOML.scalarValue(code) == "false" {
                    disabledCodexHooks.insert(path[2])
                }
            }
        }
        return true
    }
}
