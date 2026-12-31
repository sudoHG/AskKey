import CryptoKit
import Foundation

/// File evidence only. No capability, trust, process or Broker probes.
/// Keep fingerprints in memory so a check can outlast a refresh without
/// retaining the user's configuration.
package struct ClientSettingsReader {
    private let home: URL
    private let helper: URL
    package private(set) var complete = true
    package private(set) var fingerprints: [Data?] = []
    package private(set) var backsUpSettings = false

    package init(home: URL, helper: URL) {
        self.home = home
        self.helper = helper
    }

    private mutating func record(_ bytes: Data?) {
        fingerprints.append(bytes.map { Data(SHA256.hash(data: $0)) })
    }

    /// Capture every input, even if another input is unsafe or malformed.
    /// Never substitute a missing-file fingerprint for a failed read.
    private mutating func capture<T>(_ read: () throws -> T?, bytes: (T) -> Data) -> T? {
        do {
            let value = try read()
            record(value.map(bytes))
            return value
        } catch {
            complete = false
            fingerprints.append(nil)
            return nil
        }
    }

    static func read(_ url: URL, maximumBytes: Int = CodexUserMCPAdapter.maximumConfigBytes) throws -> Data? {
        try CodexHookDirectorySafety.inspect(url.deletingLastPathComponent(), error: ClientConfigFileIO.Failure.unsafe)
        do {
            let file = try ClientConfigFileIO.readRegularFile(url, maximumBytes: maximumBytes)
            guard file.mode & 0o400 != 0 else { throw ClientConfigFileIO.Failure.unsafe }
            return file.bytes
        } catch ClientConfigFileIO.Failure.notFound {
            return nil
        }
    }

    package mutating func commandClient(_ client: CommandDiscoveryClient) throws -> Bool {
        let hook = try client.configuration(home: home, helper: helper, backupDirectory: home)
        let snapshot = capture({
            try hook.format == .antigravityMember ? hook.antigravitySnapshot()
                : hook.readSnapshot(at: hook.hooksURL, checkParent: true)
        }, bytes: \.bytes)
        let present: Bool
        let existing: Bool
        switch client {
        case .claude:
            let url = home.appendingPathComponent(".claude.json")
            let data = capture({ try Self.read(url, maximumBytes: Self.claudeLimit) }, bytes: { $0 })
            existing = false // The CLI owns the entry. Only the hook file is backed up.
            if let data {
                let document = try JSONCDocument(data, syntax: .json, allowsUnpairedSurrogates: true)
                // Project history changes constantly. Retain only the MCP fingerprint.
                let entries = [document.value(at: ["mcpServers"]), document.value(at: ["disabledMcpServers"]),
                               document.value(at: ["projects", home.path, "mcpServers", "askkey"])]
                fingerprints.removeLast()
                record(Data(String(describing: entries.map { $0?.sortedMembers }).utf8))
                present = try Self.claudeEntry(document, home: home, helper: helper)
            } else { present = false }
        case .cursor:
            let adapter = CursorUserMCPAdapter(homeDirectory: home, backupDirectory: home, helperURL: helper,
                                               brokerSocketPath: "")
            let data = capture({ try Self.read(adapter.userConfigURL) }, bytes: { $0 })
            existing = data != nil
            present = try data.map { try adapter.acceptedEntry(in: adapter.decodeObject($0)) } ?? false
        case .grok:
            let url = home.appendingPathComponent(".grok/config.toml")
            let data = capture({ try Self.read(url) }, bytes: { $0 })
            existing = data != nil
            present = try GrokCLIAdapter.acceptedEntry(in: text(data), helper: helper.path)
        case .copilot:
            let adapter = CopilotMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                            brokerSocketPath: "")
            let file = capture({ try adapter.writer.read() }, bytes: \.bytes)
            let settings = capture({ try Self.read(adapter.settingsURL) }, bytes: { $0 })
            existing = file != nil
            if let settings, try CopilotMCPAdapter.isDisabled(in: settings) { throw CopilotMCPError.disabledEntry }
            let entry = try file.map { try adapter.parseFile($0).entry } ?? .absent
            guard entry != .different else { throw CopilotMCPError.conflictingEntry }
            present = entry == .matching
        case .antigravity:
            let adapter = AntigravityMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                                brokerSocketPath: "")
            let file = capture({ try adapter.writer.read() }, bytes: \.bytes)
            existing = file != nil
            switch try adapter.entry.state(of: file?.bytes) {
            case .matching: present = true
            case .absent: present = false
            default: throw AntigravityMCPError.conflictingEntry
            }
        }
        guard complete else { throw ClientConfigFileIO.Failure.unsafe }
        let plan = try hook.makePlan(snapshot: snapshot, definition: hook.makeDefinition())
        backsUpSettings = (!present && existing) || (plan.changed && snapshot != nil)
        if present && plan.changed { throw CommandDiscoveryHookConfigurationError.customHookMismatch }
        return present
    }

    private func text(_ bytes: Data?) throws -> String {
        guard let bytes else { return "" }
        guard let text = String(data: bytes, encoding: .utf8) else { throw CodexUserMCPError.illegalConfig }
        return text
    }

    package mutating func codex() throws -> Bool {
        let url = CodexUserMCP.userConfigURL(home: home)
        let hook = CodexDiscoveryHookConfiguration(hooksURL: home.appendingPathComponent(".codex/hooks.json"),
                                                   backupDirectory: home)
        let data = capture({ try Self.read(url) }, bytes: { $0 })
        let snapshot = capture({ try hook.readHooksSnapshot() }, bytes: \.bytes)
        guard complete else { throw ClientConfigFileIO.Failure.unsafe }
        // Enabling trust also changes config.toml during reminder-only repair.
        backsUpSettings = data != nil
        let config = try text(data)
        let present = try CodexAskKeyTOML.hasServer(in: config, named: "askkey")
        if present, try CodexAskKeyTOML.entryState(in: config, helper: helper.path) != .matching {
            throw CodexUserMCPError.illegalConfig
        }
        let matches = try hook.matchingHookGroups(in: hook.parseDocument(snapshot?.bytes ?? Data()))
        try hook.validateOwnHook(matches)
        let installed = matches.count == CodexDiscoveryHookConfiguration.expectedEvents.count
            && matches.allSatisfy { !$0.legacy }
        if !installed && snapshot != nil { backsUpSettings = true }
        guard present else { return false }
        guard installed else { throw CodexDiscoveryHookConfigurationError.customHookMismatch }
        var trusted = Set<String>()
        let keys = Set(matches.map { match in
            let event = match.eventName == "PreToolUse" ? "pre_tool_use" : "post_tool_use"
            return "\(hook.hooksURL.path):\(event):\(match.index):0"
        })
        for section in try CodexAskKeyTOML.sections(in: config) {
            let path = section.name?.parts ?? []
            for line in CodexAskKeyTOML.lines(of: section.body, newline: section.newline) {
                let code = CodexAskKeyTOML.codePortion(line)
                guard let key = CodexAskKeyTOML.keyName(code) else { continue }
                if path == ["features"], key == "hooks", try CodexAskKeyTOML.scalarValue(code) == "false" {
                    throw CodexUserMCPError.illegalConfig
                }
                guard path.count == 3, path.starts(with: ["hooks", "state"]), keys.contains(path[2]) else { continue }
                if key == "enabled", try CodexAskKeyTOML.scalarValue(code) == "false" {
                    throw CodexUserMCPError.illegalConfig
                }
                if key == "trusted_hash", try !CodexAskKeyTOML.scalarValue(code).isEmpty { trusted.insert(path[2]) }
            }
        }
        guard trusted == keys else { throw CodexDiscoveryHookConfigurationError.customHookMismatch }
        return true
    }

    package mutating func openCode() throws -> Bool {
        let files = OpenCodeConfigFiles(directory: home.appendingPathComponent(".config/opencode"),
                                        backupDirectory: home)
        let entry = OpenCodeMCPEntry(helperPath: helper.path)
        let json = capture({ try files.json.read() }, bytes: \.bytes)
        let jsonc = capture({ try files.jsonc.read() }, bytes: \.bytes)
        let legacy = capture({ try files.legacy.read() }, bytes: \.bytes)
        guard complete else { throw ClientConfigFileIO.Failure.unsafe }
        try files.checkLegacy(legacy)
        let target = try files.target(jsonSnapshot: json, jsoncSnapshot: jsonc)
        backsUpSettings = target.snapshot != nil
        switch try entry.inspect(target.snapshot?.bytes).state {
        case .matching: return true
        case .absent: return false
        default: throw OpenCodeMCPError.conflictingEntry
        }
    }

    static let claudeLimit = 32 * 1_048_576

    static func claudeEntry(_ document: JSONCDocument, home: URL, helper: URL) throws -> Bool {
        guard case .object = document.root.kind else { throw ClaudeCodeMCPError.unreadableConfiguration }
        if document.value(at: ["projects", home.path, "mcpServers", "askkey"]) != nil {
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
        guard entry.matchesServer(.object([
            ("type", .string("stdio")), ("command", .string(helper.path)), ("args", .array([.string("mcp")]))
        ])) else { throw ClaudeCodeMCPError.conflictingEntry }
        return true
    }
}
