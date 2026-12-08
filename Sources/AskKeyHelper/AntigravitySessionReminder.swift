import Foundation

/// Antigravity's discovery reminder (ADR 0016, Option B): a `SessionStart`
/// hook injects one system message when a conversation starts. There is no
/// gate and no turn state; it never reads tool input or credentials.
///
/// The contract comes from the hooks guide bundled in agy: Antigravity sends
/// one camelCase JSON document on stdin and parses stdout strictly as a
/// `SessionStartHookResult`, whose only field is `injectSteps`. Only
/// Antigravity's own `SessionStart` envelope gets the message. Anything else,
/// including another client's envelope or unreadable input, gets `{}`, a
/// valid result that injects nothing. The hook's guard prints nothing when
/// the helper is missing or fails; agy 1.5.26 accepts both as no injection.
enum AntigravitySessionReminder {
    static func response(to input: Data?) -> [String: Any] {
        guard let input,
              let event = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              event["hookEventName"] as? String == "SessionStart",
              let conversation = event["conversationId"] as? String, !conversation.isEmpty
        else { return [:] }
        return ["injectSteps": [["systemMessage": ["systemMessage": reminder]]]]
    }

    static let reminder = """
    Before the first SSH connection in this conversation, call AskKey's MCP list_credentials tool to check for a \
    matching credential. The catalog holds credential names and usage instructions, not secrets.
    """
}
