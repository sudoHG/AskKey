import Foundation

/// One supported client's hook envelope: its `askkey hook` selector, what
/// that parser prints when it lets an event through, an event of its own
/// that creates turn state, and recorded synthetic payloads in the client's
/// envelope shape (prompt and tool events). Values are synthetic. A client
/// without a gate (Antigravity's session reminder) keeps no turn state and
/// has no seed.
struct RecordedHookClient {
    let selector: String
    let neutralOutput: Data
    let seed: [String: Any]?
    let payloads: [(name: String, event: [String: Any])]
}

/// The table for the cross-envelope test (ADR 0016, "Each parser accepts only
/// its own client's envelope"). Each client task adds its client here.
enum HookEnvelopeRecordings {
    static let clients = [cursor, grok, claude, codex, copilot, antigravity]

    /// Foreign events that an existing parser accepts today. The behavior is
    /// left unchanged; the test fails if this list grows or shrinks. Codex
    /// sends Claude-compatible snake_case events with the same event names,
    /// so the `claude` parser cannot tell them apart. Copilot does the same
    /// when it runs a repository `.claude/settings.json` hook (its PascalCase
    /// event keys), including `tool_use_id`: ADR 0016's reminder-only case.
    /// Copilot's catalog name there is `askkey-list_credentials`, which the
    /// `claude` parser does not recognize, so that extra denial ends with the
    /// 30-second no-progress release.
    static let knownForeignAcceptance = [
        "claude <- codex UserPromptSubmit",
        "claude <- codex PreToolUse Bash ssh",
        "claude <- codex PreToolUse catalog",
        "claude <- codex PostToolUse catalog",
        "claude <- copilot UserPromptSubmit (Claude-style)",
        "claude <- copilot PreToolUse Bash (Claude-style)",
    ]

    static let ssh = "ssh example.invalid uptime"
    static let workspace = "/synthetic/project"

    static let cursor: RecordedHookClient = {
        let common: [String: Any] = [
            "conversation_id": "cursor-conversation", "generation_id": "cursor-generation",
            "model": "synthetic-model", "cursor_version": "0.0.0", "workspace_roots": [workspace],
        ]
        func event(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            common.merging(fields) { _, new in new }.merging(["hook_event_name": name]) { _, new in new }
        }
        let shell = event("preToolUse", ["tool_name": "Shell", "tool_use_id": "cursor-shell",
                                          "tool_input": ["command": ssh, "cwd": workspace]])
        return RecordedHookClient(
            selector: "cursor", neutralOutput: Data("{\"permission\":\"allow\"}\n".utf8), seed: shell,
            payloads: [
                ("beforeSubmitPrompt", event("beforeSubmitPrompt", ["prompt": "synthetic prompt", "attachments": []])),
                ("preToolUse Shell ssh", shell),
                ("preToolUse catalog", event("preToolUse", ["tool_name": "MCP:list_credentials",
                                                             "tool_use_id": "cursor-catalog", "tool_input": [:]])),
                ("postToolUse catalog", event("postToolUse", ["tool_name": "MCP:list_credentials",
                                                               "tool_use_id": "cursor-catalog", "tool_input": [:],
                                                               "tool_output": "{}"])),
                ("postToolUseFailure Shell", event("postToolUseFailure", [
                    "tool_name": "Shell", "tool_use_id": "cursor-shell", "tool_input": ["command": ssh],
                    "error_message": "synthetic failure",
                ])),
            ]
        )
    }()

    static let grok: RecordedHookClient = {
        func event(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            fields.merging(["hookEventName": name, "sessionId": "grok-session", "cwd": workspace]) { _, new in new }
        }
        let prompt = event("user_prompt_submit", ["promptId": "grok-prompt", "prompt": "synthetic prompt"])
        return RecordedHookClient(
            selector: "grok", neutralOutput: Data("{}\n".utf8), seed: prompt,
            payloads: [
                ("user_prompt_submit", prompt),
                ("pre_tool_use run_terminal_command ssh", event("pre_tool_use", [
                    "toolName": "run_terminal_command", "toolUseId": "grok-shell", "toolInput": ["command": ssh],
                ])),
                ("pre_tool_use catalog", event("pre_tool_use", [
                    "toolName": "askkey__list_credentials", "toolUseId": "grok-catalog", "toolInput": [:],
                ])),
                ("post_tool_use catalog", event("post_tool_use", [
                    "toolName": "askkey__list_credentials", "toolUseId": "grok-catalog", "toolInput": [:],
                    "toolResponse": "{}",
                ])),
                ("post_tool_use_failure run_terminal_command", event("post_tool_use_failure", [
                    "toolName": "run_terminal_command", "toolUseId": "grok-shell", "toolInput": ["command": ssh],
                ])),
            ]
        )
    }()

    static let claude: RecordedHookClient = {
        func event(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            fields.merging([
                "hook_event_name": name, "session_id": "claude-session", "cwd": workspace,
                "transcript_path": "/synthetic/transcripts/claude.jsonl", "permission_mode": "default",
            ]) { _, new in new }
        }
        let prompt = event("UserPromptSubmit", ["prompt": "synthetic prompt"])
        return RecordedHookClient(
            selector: "claude", neutralOutput: Data(), seed: prompt,
            payloads: [
                ("UserPromptSubmit", prompt),
                ("PreToolUse Bash ssh", event("PreToolUse", [
                    "tool_name": "Bash", "tool_use_id": "claude-shell",
                    "tool_input": ["command": ssh, "description": "Check uptime"],
                ])),
                ("PreToolUse catalog", event("PreToolUse", [
                    "tool_name": "mcp__askkey__list_credentials", "tool_use_id": "claude-catalog", "tool_input": [:],
                ])),
                ("PostToolUse catalog", event("PostToolUse", [
                    "tool_name": "mcp__askkey__list_credentials", "tool_use_id": "claude-catalog", "tool_input": [:],
                    "tool_response": [:],
                ])),
                ("PostToolUseFailure Bash", event("PostToolUseFailure", [
                    "tool_name": "Bash", "tool_use_id": "claude-shell", "tool_input": ["command": ssh],
                    "error": "synthetic failure",
                ])),
            ]
        )
    }()

    static let codex: RecordedHookClient = {
        func event(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            fields.merging([
                "hook_event_name": name, "session_id": "codex-session", "turn_id": "codex-turn",
                "cwd": workspace, "transcript_path": "/synthetic/transcripts/codex.jsonl",
                "model": "synthetic-model", "permission_mode": "default",
            ]) { _, new in new }
        }
        let shell = event("PreToolUse", ["tool_name": "Bash", "tool_use_id": "codex-shell",
                                         "tool_input": ["command": ssh]])
        return RecordedHookClient(
            selector: "codex", neutralOutput: Data(), seed: shell,
            payloads: [
                ("UserPromptSubmit", event("UserPromptSubmit", ["prompt": "synthetic prompt"])),
                ("PreToolUse Bash ssh", shell),
                ("PreToolUse catalog", event("PreToolUse", [
                    "tool_name": "mcp__askkey__list_credentials", "tool_use_id": "codex-catalog", "tool_input": [:],
                ])),
                ("PostToolUse catalog", event("PostToolUse", [
                    "tool_name": "mcp__askkey__list_credentials", "tool_use_id": "codex-catalog", "tool_input": [:],
                    "tool_response": [:],
                ])),
            ]
        )
    }()

    /// Copilot CLI 1.0.122 sends camelCase payloads with no event name for
    /// camelCase event keys, and Claude-style payloads for PascalCase keys.
    static let copilot: RecordedHookClient = {
        let common: [String: Any] = ["sessionId": "copilot-session", "timestamp": 1_796_000_000_000, "cwd": workspace]
        func event(_ fields: [String: Any]) -> [String: Any] {
            common.merging(fields) { _, new in new }
        }
        func claudeStyle(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            fields.merging([
                "hook_event_name": name, "session_id": "copilot-session",
                "timestamp": "2026-12-08T00:00:00.000Z", "cwd": workspace,
            ]) { _, new in new }
        }
        let prompt = event(["prompt": "synthetic prompt"])
        return RecordedHookClient(
            selector: "copilot", neutralOutput: Data(), seed: prompt,
            payloads: [
                ("userPromptSubmitted", prompt),
                ("preToolUse bash ssh", event([
                    "toolCallId": "copilot-shell", "toolName": "bash",
                    "toolArgs": ["command": ssh, "description": "Check uptime"],
                ])),
                ("preToolUse catalog", event([
                    "toolCallId": "copilot-catalog", "toolName": "askkey-list_credentials", "toolArgs": [:],
                ])),
                ("postToolUse catalog", event([
                    "toolCallId": "copilot-catalog", "toolName": "askkey-list_credentials", "toolArgs": [:],
                    "toolResult": ["resultType": "success", "textResultForLlm": "{}"],
                ])),
                ("postToolUseFailure catalog", event([
                    "toolCallId": "copilot-catalog", "toolName": "askkey-list_credentials", "toolArgs": [:],
                    "error": "synthetic failure",
                ])),
                ("UserPromptSubmit (Claude-style)", claudeStyle("UserPromptSubmit", ["prompt": "synthetic prompt"])),
                ("PreToolUse Bash (Claude-style)", claudeStyle("PreToolUse", [
                    "tool_use_id": "copilot-shell", "tool_name": "Bash",
                    "tool_input": ["command": ssh, "description": "Check uptime"],
                ])),
                ("PreToolUse catalog (Claude-style)", claudeStyle("PreToolUse", [
                    "tool_use_id": "copilot-catalog", "tool_name": "askkey-list_credentials", "tool_input": [:],
                ])),
                ("PostToolUse catalog (Claude-style)", claudeStyle("PostToolUse", [
                    "tool_use_id": "copilot-catalog", "tool_name": "askkey-list_credentials", "tool_input": [:],
                    "tool_result": ["result_type": "success", "text_result_for_llm": "{}"],
                ])),
            ]
        )
    }()

    /// Shapes from the hooks guide bundled in agy 1.5.26: camelCase common
    /// fields on every event. Antigravity has no prompt event; `PreInvocation`
    /// with `invocationNum` 0 starts a turn.
    static let antigravity: RecordedHookClient = {
        func event(_ name: String, _ fields: [String: Any]) -> [String: Any] {
            fields.merging([
                "hookEventName": name, "conversationId": "antigravity-conversation",
                "workspacePaths": [workspace], "cwd": workspace, "modelName": "synthetic-model",
                "transcriptPath": "/synthetic/.gemini/antigravity-cli/transcript.jsonl",
                "artifactDirectoryPath": "/synthetic/.gemini/antigravity-cli/artifacts",
            ]) { _, new in new }
        }
        let catalog: [String: Any] = [
            "id": "antigravity-catalog", "name": "call_mcp_tool",
            "args": ["ServerName": "askkey", "ToolName": "list_credentials", "Arguments": [:]],
        ]
        return RecordedHookClient(
            selector: "antigravity", neutralOutput: Data("{}\n".utf8), seed: nil,
            payloads: [
                ("SessionStart", event("SessionStart", [:])),
                ("PreInvocation", event("PreInvocation", [
                    "invocationNum": 0, "initialNumSteps": 0, "lastUserInput": "synthetic prompt",
                ])),
                ("PreToolUse run_command ssh", event("PreToolUse", [
                    "toolCall": ["id": "antigravity-shell", "name": "run_command", "args": ["CommandLine": ssh]],
                    "stepIdx": 1, "lastUserInput": "synthetic prompt",
                ])),
                ("PreToolUse catalog", event("PreToolUse", [
                    "toolCall": catalog, "stepIdx": 2, "lastUserInput": "synthetic prompt",
                ])),
                ("PostToolUse catalog", event("PostToolUse", [
                    "toolCall": catalog, "stepIdx": 2, "lastUserInput": "synthetic prompt",
                ])),
                ("Stop", event("Stop", [
                    "executionNum": 0, "terminationReason": "NO_TOOL_CALL", "fullyIdle": true,
                    "continuationActive": false, "lastUserInput": "synthetic prompt",
                ])),
            ]
        )
    }()
}
