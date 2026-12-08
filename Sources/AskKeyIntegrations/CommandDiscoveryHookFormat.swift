import Darwin
import Foundation

public enum CommandDiscoveryHookFormat: String, Equatable, Sendable {
    case cursorMerged
    case grokOwned
    case claudeMerged
    case copilotOwned
    case antigravityMember

    var name: String {
        switch self {
        case .cursorMerged: return "Cursor"
        case .grokOwned: return "Grok"
        case .claudeMerged: return "Claude Code"
        case .copilotOwned: return "GitHub Copilot"
        case .antigravityMember: return "Antigravity"
        }
    }

    var invocationMarker: String {
        switch self {
        case .cursorMerged: return "hook cursor"
        case .grokOwned: return "hook grok"
        case .claudeMerged: return "hook claude"
        case .copilotOwned: return "hook copilot"
        case .antigravityMember: return "hook antigravity"
        }
    }

    /// Whether the hook file must have a single link and neither it nor its
    /// directory may be writable by group or others: Claude Code's settings,
    /// Copilot's owned file and Antigravity's hooks file (whose reads and
    /// writes go through `ClientConfigFileWriter`, which checks the same).
    var requiresPrivateFile: Bool {
        self == .claudeMerged || self == .copilotOwned || self == .antigravityMember
    }

    /// Handler members that hold shell text. A Copilot handler runs `bash`
    /// on macOS; `command` sets both shells and `powershell` is Windows'.
    var handlerCommandKeys: [String] {
        self == .copilotOwned ? ["bash", "powershell", "command"] : ["command"]
    }
}
