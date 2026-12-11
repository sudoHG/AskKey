import Foundation

/// How the `askkey` entry in the Codex config file compares with Ask Key's,
/// read from the file alone.
public enum CodexAskKeyEntryState: Equatable, Sendable {
    /// Ask Key's command and arguments, turned on.
    case matching
    /// `enabled = false`, whatever its command.
    case disabled
    /// Another command or other arguments.
    case different
    /// No entry Ask Key can compare: none, a turned-on inline entry, one in
    /// a form Ask Key's reader does not parse, or a file it could not read.
    case unknown
}
