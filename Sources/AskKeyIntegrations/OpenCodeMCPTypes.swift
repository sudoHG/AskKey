import Foundation

/// What `connect` would do for OpenCode, read without writing.
public struct OpenCodeMCPPlan: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// No `askkey` entry: `connect` adds `mcp.servers.askkey`.
        case absent
        /// The whole entry is what Ask Key writes, in the V2 or the V1 shape.
        case matching
        /// An `askkey` entry with anything else; it is left untouched.
        case different
        /// A disabled `askkey` entry; it is left untouched.
        case disabled
        /// Both `mcp.askkey` and `mcp.servers.askkey`; both are left untouched.
        case duplicate
    }

    /// The `opencode --version` output after preflight.
    public let version: String
    /// The global configuration file that `connect` edits, or creates when
    /// neither `opencode.json` nor `opencode.jsonc` exists.
    public let file: URL
    public let state: State
    /// Identifies the file as it was planned, so `connect` writes only over
    /// that file. It holds a digest, never the file's contents.
    let fingerprint: Data?

    /// Whether `connect` creates `file` rather than replacing it. A created
    /// file has no backup: undoing the write removes it.
    public var createsFile: Bool { fingerprint == nil }
}

public struct OpenCodeMCPStatus: Equatable, Sendable {
    public let connected: Bool
    /// `ok`, `not_configured`, `configuration_conflict`, `configuration_disabled`,
    /// `client_mismatch` (OpenCode does not resolve `askkey`), `client_override`
    /// (OpenCode resolves another or a disabled `askkey`, for example from
    /// system or managed settings), `client_unreadable` (`debug config` failed
    /// or printed something unexpected), `helper_signature`, `helper_contract`
    /// or `broker_unhealthy`. The three `client_` reasons come only from
    /// OpenCode's resolution, which runs only when every global file already
    /// has a top-level `$schema`.
    public let reason: String
    public let version: String
    public let helperVersion: String
}

/// Failures carry no client output: `opencode debug config` prints the
/// user's whole configuration, including provider keys.
public enum OpenCodeMCPError: Error, Equatable, Sendable {
    /// No `opencode` executable in the searched locations.
    case notInstalled
    /// `opencode --version` failed, printed anything but a dotted version, or
    /// reported an untested major version or one below the minimum.
    case unsupportedVersion
    /// A configuration file, its directories or the backup directory failed
    /// the safety checks.
    case unsafeConfiguration
    /// A configuration file is not JSONC with objects at the root, `mcp` and
    /// `mcp.servers`.
    case invalidConfiguration
    /// `opencode.json` and `opencode.jsonc` both exist, and both or neither
    /// have an `mcp` member.
    case ambiguousConfiguration
    case conflictingEntry
    case disabledEntry
    /// `mcp.askkey` and `mcp.servers.askkey` are both present.
    case duplicateEntry
    /// The file changed after it was planned; nothing was written.
    case configurationChanged
    /// Another writer saved during the swap: both files are kept, one at the
    /// configuration path and one at `preserved`.
    case interveningWriter(preserved: URL)
    case writeFailed
    /// The file no longer holds exactly what Ask Key wrote, so it was left alone.
    case restoreFailed
    case verificationFailed(String)
    /// The write failed and the file is not back as planned; `backup` holds the original.
    indirect case failedKeepingBackup(OpenCodeMCPError, backup: URL)
    /// Verification failed and undoing the write failed too. `backup` holds the
    /// original when Ask Key replaced an existing file.
    indirect case rollbackFailed(original: OpenCodeMCPError, cleanup: OpenCodeMCPError, backup: URL?)
    case cancelled
    case timeout
    case outputTooLarge
    case processFailed
}

extension OpenCodeMCPError {
    init(_ failure: ClientConfigFileWriter.Failure) {
        switch failure {
        case .unsafeFile, .unsafeDirectory, .unsafeBackupDirectory, .fileTooLarge: self = .unsafeConfiguration
        case .concurrentModification: self = .configurationChanged
        case .interveningWriter(let preserved): self = .interveningWriter(preserved: preserved)
        case .backupFailed, .writeFailed: self = .writeFailed
        case .readbackFailed: self = .verificationFailed("readback")
        case .restoreFailed: self = .restoreFailed
        case .failedKeepingBackup(let underlying, let backup):
            self = .failedKeepingBackup(OpenCodeMCPError(underlying), backup: backup)
        }
    }

    init(_ error: Error) {
        switch error {
        case let error as OpenCodeMCPError: self = error
        case let failure as ClientConfigFileWriter.Failure: self.init(failure)
        default: self = .processFailed
        }
    }
}
