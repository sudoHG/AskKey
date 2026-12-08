import Foundation

/// GitHub Copilot's discovery hook (`askkey hook copilot`, ADR 0016).
///
/// Ask Key's hook file uses Copilot's camelCase event keys, whose payloads
/// were recorded from Copilot CLI 1.0.122. They name no event, so the event
/// is told by its own fields. Every event has `sessionId`, a numeric
/// `timestamp` and `cwd`. `userPromptSubmitted` adds `prompt`; tool events add
/// `toolName`, `toolArgs` (an object; a JSON string is decoded too) and an
/// optional `toolCallId`, then `toolResult` after a successful call or
/// `error` after a failed one. There is no turn ID. Anything else, including
/// Copilot's own Claude-style payloads and other clients' envelopes, gets the
/// neutral result and leaves turn state untouched.
enum CopilotDiscoveryHook {
    enum Event: Equatable {
        case prompt(session: String)
        case tool(session: String, name: String, after: Bool, command: String?)
    }

    static let shellTool = "bash"
    /// Copilot names MCP tools `<server>-<tool>`; `<server>/<tool>` is the
    /// spelling its MCP hooks use, accepted here as the same catalog.
    static let catalogTools: Set<String> = ["askkey-list_credentials", "askkey/list_credentials"]

    static func response(input: [String: Any], store: DiscoveryTurnStore) throws -> [String: Any] {
        guard let event = event(in: input) else { return [:] }
        switch event {
        case .prompt(let session):
            try store.beginCopilotTurn(session: session)
            return [:]
        case .tool(let session, let name, let after, let command):
            if catalogTools.contains(name) {
                _ = try store.copilotCatalogAttemptSettled(session: session, catalog: after ? .after : .before)
                return [:]
            }
            guard name == shellTool, !after, let command,
                  CredentialDiscoveryGuard.isSSHConnection(command),
                  try !store.copilotCatalogAttemptSettled(session: session, catalog: nil) else { return [:] }
            return ["permissionDecision": "deny", "permissionDecisionReason": CommandDiscoveryHook.reminder]
        }
    }

    static func event(in input: [String: Any]) -> Event? {
        guard input["hookEventName"] == nil, input["hook_event_name"] == nil,
              let session = input["sessionId"] as? String, !session.isEmpty,
              let timestamp = input["timestamp"] as? NSNumber,
              CFGetTypeID(timestamp) != CFBooleanGetTypeID(),
              input["cwd"] is String else { return nil }
        let toolKeys = ["toolName", "toolArgs", "toolCallId", "toolResult", "error"]
        guard toolKeys.contains(where: { input[$0] != nil }) else {
            guard input["prompt"] is String, input["transformedPrompt"] == nil else { return nil }
            return .prompt(session: session)
        }
        guard input["prompt"] == nil, let name = input["toolName"] as? String,
              let arguments = input["toolArgs"] else { return nil }
        if let call = input["toolCallId"] {
            guard let call = call as? String, !call.isEmpty else { return nil }
        }
        let after: Bool
        switch (input["toolResult"], input["error"]) {
        case (nil, nil): after = false
        case (is [String: Any], nil), (nil, is String): after = true
        default: return nil
        }
        return .tool(session: session, name: name, after: after, command: command(in: arguments))
    }

    private static func command(in arguments: Any) -> String? {
        if let object = arguments as? [String: Any] { return object["command"] as? String }
        guard let text = arguments as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return nil
        }
        return object["command"] as? String
    }
}
