import Foundation
import AskKeySystem

public enum CommandDiscoveryClient: String, Sendable {
    case cursor, grok, claude, copilot, antigravity

    public func hooksURL(home: URL) -> URL {
        switch self {
        case .cursor: return home.appendingPathComponent(".cursor/hooks.json")
        case .grok: return home.appendingPathComponent(".grok/hooks/askkey-discovery.json")
        case .claude: return home.appendingPathComponent(".claude/settings.json")
        case .copilot: return home.appendingPathComponent(".copilot/hooks/askkey-discovery.json")
        case .antigravity: return home.appendingPathComponent(".gemini/config/hooks.json")
        }
    }

    public var format: CommandDiscoveryHookFormat {
        switch self {
        case .cursor: return .cursorMerged
        case .grok: return .grokOwned
        case .claude: return .claudeMerged
        case .copilot: return .copilotOwned
        case .antigravity: return .antigravityMember
        }
    }

    /// Cursor, Grok and Claude Code keep the plain command (Codex's hook has
    /// its own writer). Clients whose hooks deny a tool call when the hook
    /// fails opt in to the guarded form.
    var commandForm: CommandDiscoveryHookCommandForm {
        switch self {
        case .cursor, .grok, .claude: return .plain
        case .copilot, .antigravity: return .guarded
        }
    }

    /// Definitions contain only a signed helper path and a client selector.
    /// Event input stays on stdin; it never becomes executable shell text.
    public func definition(helper: URL) throws -> Data {
        let command = Self.hookCommand(helper: helper, selector: rawValue, form: commandForm)
        let root: [String: Any]
        switch self {
        case .cursor:
            let handler: [String: Any] = ["command": command, "timeout": 3, "matcher": "Shell|MCP:.*"]
            root = ["version": 1, "hooks": [
                "preToolUse": [handler], "postToolUse": [handler], "postToolUseFailure": [handler],
            ]]
        case .grok:
            let commandHandler: [String: Any] = ["type": "command", "command": command, "timeout": 3]
            let toolHandler: [String: Any] = [
                "matcher": "^(run_terminal_command|askkey__list_credentials)$", "hooks": [commandHandler],
            ]
            root = ["hooks": [
                "UserPromptSubmit": [["hooks": [commandHandler]]],
                "PreToolUse": [toolHandler], "PostToolUse": [toolHandler], "PostToolUseFailure": [toolHandler],
            ]]
        case .claude:
            let handler: [String: Any] = ["type": "command", "command": command, "timeout": 3]
            let group: [String: Any] = ["matcher": "Bash|mcp__askkey__list_credentials", "hooks": [handler]]
            root = ["hooks": [
                "UserPromptSubmit": [["hooks": [handler]]],
                "PreToolUse": [group], "PostToolUse": [group], "PostToolUseFailure": [group],
            ]]
        case .copilot:
            // camelCase event keys select Copilot's own payload, which Claude
            // Code never sends. Tool names: `bash` and `<server>-<tool>`
            // (Copilot CLI 1.0.122); the `/` form is the MCP-hook spelling.
            let prompt: [String: Any] = ["type": "command", "bash": command, "timeoutSec": 3]
            var tool = prompt
            tool["matcher"] = "^(bash|askkey[-/]list_credentials)$"
            root = ["version": 1, "hooks": [
                "userPromptSubmitted": [prompt],
                "preToolUse": [tool], "postToolUse": [tool], "postToolUseFailure": [tool],
            ]]
        case .antigravity:
            // ADR 0016, Option B: one `SessionStart` handler, which Antigravity
            // takes directly, without a matcher group. No tool events.
            let handler: [String: Any] = ["type": "command", "command": command, "timeout": 10]
            root = [CommandDiscoveryHookConfiguration.antigravityHookName: ["SessionStart": [handler]]]
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])
    }

    public func configuration(home: URL, helper: URL, backupDirectory: URL) throws -> CommandDiscoveryHookConfiguration {
        CommandDiscoveryHookConfiguration(hooksURL: hooksURL(home: home), backupDirectory: backupDirectory,
            expectedHooks: try definition(helper: helper), format: format)
    }

    /// Probes the installed helper's actual command surface, so an old helper
    /// cannot leave a newly installed rule pointing at an unsupported command.
    public func verifyHelper(_ helper: URL, workingDirectory: URL) throws {
        let result = try RestrictedProcess.run(.init(
            executable: helper, arguments: ["hook", "capabilities"],
            environment: ProcessInfo.processInfo.environment, currentDirectory: workingDirectory,
            timeout: 3, maximumOutputBytes: 8192
        ))
        guard !result.timedOut, result.status == 0,
              let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              json["protocolVersion"] as? Int == 1,
              let clients = json["clients"] as? [String], clients.contains(rawValue) else {
            throw CommandDiscoveryIntegrationError.helperUnsupported
        }
    }
}

extension CommandDiscoveryClient {
    /// The shell text of a hook handler. The helper path is single-quoted
    /// with the existing escaping; the selector is a fixed client name.
    ///
    /// The guarded form (ADR 0016) prints nothing and exits 0 when the helper
    /// is not an executable file or exits non-zero, for example after Ask Key
    /// is deleted or downgraded to a helper without the selector. The helper
    /// writes its result once, at the end, and reports usage errors on
    /// stderr, so a failed run leaves stdout empty; a result it does print
    /// passes through unchanged. For Antigravity the helper's own neutral
    /// result is `{}`; agy 1.5.26 accepts both `{}` and empty output as no
    /// injection.
    static func hookCommand(helper: URL, selector: String, form: CommandDiscoveryHookCommandForm) -> String {
        precondition(!selector.isEmpty && selector.unicodeScalars.allSatisfy { ("a"..."z").contains($0) },
                     "Hook selectors are fixed lowercase client names")
        let quoted = "'" + helper.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        switch form {
        case .plain: return quoted + " hook " + selector
        case .guarded: return "test -x " + quoted + " || exit 0; " + quoted + " hook " + selector + " || exit 0"
        }
    }
}

/// How a hook definition runs the helper; see `CommandDiscoveryClient.hookCommand`.
enum CommandDiscoveryHookCommandForm: Sendable {
    case plain, guarded
}

public enum CommandDiscoveryIntegrationError: Error, Equatable, Sendable {
    case helperUnsupported
}
