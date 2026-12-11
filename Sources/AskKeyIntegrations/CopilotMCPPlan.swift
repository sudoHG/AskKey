import Foundation

/// The Copilot surfaces found on this Mac. A nil version means that surface
/// is not installed, or (for VS Code) not at a supported version.
public struct CopilotInstallation: Equatable, Sendable {
    public let cliVersion: String?
    public let vscodeVersion: String?
}

public struct CopilotMCPPlan: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case absent
        /// The user file holds exactly Ask Key's member and settings do not
        /// disable it. With the CLI, an answer of another source or a
        /// disabled entry gives `.overridden` or `.disabled` instead; any
        /// other answer (absent, different or unreadable) still gives
        /// `.matching`, and verification then reports `entry_not_loaded`
        /// (absent) or `client_mismatch`.
        case matching
        /// An `askkey` entry with anything else; left untouched.
        case different
        /// `askkey` is listed in `disabledMcpServers`; left untouched.
        case disabled
        /// Copilot resolves `askkey` from a source other than the user file.
        case overridden
    }

    public let installation: CopilotInstallation
    public let state: State
}

public struct CopilotMCPConnectionStatus: Equatable, Sendable {
    public let connected: Bool
    /// One of `ok`, `configuration_mismatch`, `entry_disabled`,
    /// `entry_overridden`, `entry_not_loaded` (Copilot answers that it has
    /// no `askkey` server), `client_mismatch` (a different or unreadable
    /// answer), `helper_signature`, `helper_contract` or `broker_unhealthy`.
    public let reason: String
    public let installation: CopilotInstallation
    public let helperVersion: String
}

public enum CopilotMCPError: Error, Equatable, Sendable {
    /// Neither Copilot CLI nor VS Code was found.
    case notInstalled
    /// Unparseable version output, an untested major version, a version below
    /// the minimum, or a CLI without the subcommands the adapter needs.
    case unsupportedVersion
    /// A configuration file or directory is not a private regular file or
    /// directory of the user, or is too large.
    case unsafeConfiguration
    /// A configuration file, or the CLI's answer about it, does not parse.
    case invalidConfiguration
    /// The helper's signature is not trusted; nothing was written.
    case untrustedHelper
    case conflictingEntry
    case disabledEntry
    case overriddenEntry
    /// The file changed after it was planned; nothing of Ask Key's remains.
    case configurationChanged
    /// Writing failed; the file is as it was planned.
    case writeFailed
    /// Another writer saved while Ask Key swapped the file. Both files are
    /// kept: one at the configuration path and one at `preserved`.
    case interveningWriter(preserved: URL, backup: URL?)
    /// The entry was written, did not verify, and was removed again. The
    /// reason is a failed status's reason other than `ok`, or `timeout`,
    /// `output_too_large`, `invalid_configuration`, `unsafe_configuration`
    /// or `process_failed` for an error that stopped verification.
    /// Cancellation is reported as `cancelled` after the removal instead.
    case verificationFailed(String)
    /// The written file could not be restored; it was left as it is and the
    /// backup of the original, when there is one, is kept.
    case restoreFailed(backup: URL?)
    case cancelled
    case timeout
    case outputTooLarge
    case processFailed
}
