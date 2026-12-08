import Foundation

/// The Antigravity surfaces found on this Mac that Ask Key supports.
public struct AntigravityInstallation: Equatable, Sendable {
    public struct App: Equatable, Sendable {
        /// The bundle's file name, `Antigravity.app` or `Antigravity IDE.app`.
        public let name: String
        /// `CFBundleShortVersionString` from the bundle's `Info.plist`.
        public let version: String
    }

    /// The `agy` version after preflight, or nil when the CLI is not installed.
    public let cliVersion: String?
    /// Supported app bundles, in search order.
    public let apps: [App]
}

/// What `connect` would do, read without writing.
public struct AntigravityMCPPlan: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// No `askkey` entry: `connect` adds one.
        case absent
        /// The whole entry is what Ask Key writes.
        case matching
        /// An `askkey` entry with anything else; it is left untouched.
        case different
        /// An `askkey` entry with `"disabled": true`; it is left untouched.
        case disabled
    }

    public let installation: AntigravityInstallation
    public let state: State
    /// Identifies the file as it was planned, so `connect` writes only over
    /// that file. It holds a digest, never the file's contents.
    let fingerprint: Data?
}

public struct AntigravityMCPStatus: Equatable, Sendable {
    public let connected: Bool
    /// `ok`, `not_configured`, `configuration_conflict`, `configuration_disabled`,
    /// `client_mismatch`, `helper_signature`, `helper_contract` or `broker_unhealthy`.
    public let reason: String
    public let installation: AntigravityInstallation
    public let helperVersion: String
}

public enum AntigravityMCPError: Error, Equatable, Sendable {
    /// Neither `agy` nor a supported app bundle name was found.
    case notInstalled
    /// The version output did not match, or the version is below the minimum
    /// or has an untested major version.
    case unsupportedVersion
    /// `agy mcp list --help` failed.
    case unsupportedCLI
    /// The file, its directories or the backup directory failed the safety checks.
    case unsafeConfiguration
    /// The file is not strict JSON with objects at the root and `mcpServers`.
    case invalidConfiguration
    case conflictingEntry
    case disabledEntry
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
    indirect case failedKeepingBackup(AntigravityMCPError, backup: URL)
    /// Verification failed and undoing the write failed too. `backup` holds the
    /// original when Ask Key replaced an existing file.
    indirect case rollbackFailed(original: AntigravityMCPError, cleanup: AntigravityMCPError, backup: URL?)
    case cancelled
    case timeout
    case outputTooLarge
    case processFailed
}

extension AntigravityMCPError {
    init(_ failure: ClientConfigFileWriter.Failure) {
        switch failure {
        case .unsafeFile, .unsafeDirectory, .unsafeBackupDirectory, .fileTooLarge: self = .unsafeConfiguration
        case .concurrentModification: self = .configurationChanged
        case .interveningWriter(let preserved): self = .interveningWriter(preserved: preserved)
        case .backupFailed, .writeFailed: self = .writeFailed
        case .readbackFailed: self = .verificationFailed("readback")
        case .restoreFailed: self = .restoreFailed
        case .failedKeepingBackup(let underlying, let backup):
            self = .failedKeepingBackup(AntigravityMCPError(underlying), backup: backup)
        }
    }

    init(_ error: Error) {
        switch error {
        case let error as AntigravityMCPError: self = error
        case let failure as ClientConfigFileWriter.Failure: self.init(failure)
        default: self = .processFailed
        }
    }
}
