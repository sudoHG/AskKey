import Darwin
import Foundation

public enum CommandDiscoveryHookConfigurationError: Error, Equatable, Sendable, LocalizedError {
    case unsafeHooksFile
    case unsafeBackupDirectory
    case invalidHooksFile
    case invalidExpectedHooks
    case fileTooLarge
    case multipleExpectedHooks
    case customHookMismatch
    case hooksDisabled
    case ownedFileConflict
    case concurrentModification
    case backupFailed
    case writeFailed
    case rollbackFailed
    /// Antigravity's hook file is not back at the planned snapshot, and the
    /// shared writer kept files for recovery: `backup` holds the original
    /// settings when the writer kept a backup, and `preserved` a version
    /// another program saved while Ask Key swapped the file. Without a
    /// backup, `file` is the hook file to check.
    case rollbackIncomplete(file: URL, backup: URL?, preserved: URL?)

    public var errorDescription: String? {
        switch self {
        case .unsafeHooksFile: return "The command-hook file is not safe."
        case .unsafeBackupDirectory: return "The command-hook backup directory is not safe."
        case .invalidHooksFile: return "The command-hook file is invalid."
        case .invalidExpectedHooks: return "The reviewed command-hook definition is invalid."
        case .fileTooLarge: return "The command-hook file is too large."
        case .multipleExpectedHooks: return "Multiple Ask Key command hooks were found."
        case .customHookMismatch: return "An Ask Key command hook has been customized."
        case .hooksDisabled: return "Claude Code hooks are disabled. Re-enable hooks in Claude Code, then check again."
        case .ownedFileConflict: return "Ask Key's dedicated command-hook file contains unknown settings."
        case .concurrentModification: return "The command-hook file changed after review."
        case .backupFailed: return "The command-hook backup failed."
        case .writeFailed: return "The command hook could not be written."
        case .rollbackFailed, .rollbackIncomplete: return "The command-hook rollback failed."
        }
    }
}
