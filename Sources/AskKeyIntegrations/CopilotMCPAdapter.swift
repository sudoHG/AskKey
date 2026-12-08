import Foundation
import AskKeySystem

/// Ask Key's MCP entry for GitHub Copilot: Copilot CLI and VS Code's Copilot
/// harness, which share `~/.copilot/mcp-config.json` (ADR 0016).
///
/// Ask Key edits the file itself, byte-preservingly, and never through
/// `copilot mcp add`, which rewrites the whole file and drops comments.
/// `COPILOT_HOME` is not followed: the App cannot see the user's shell.
public struct CopilotMCPAdapter: Sendable {
    /// Provisional floors until the real-client receipt: the Copilot CLI
    /// version the contract was captured from (#397), and the first VS Code
    /// release whose default harness is the Copilot harness.
    public static let minimumCLIVersion = "1.0.122"
    public static let minimumVSCodeVersion = "1.143.0"

    /// Serializes this adapter's writes within the App.
    static let mutationLock = NSLock()

    public let homeDirectory: URL
    public let helperURL: URL
    public let backupDirectory: URL
    public let brokerSocketPath: String
    public let signing: CodexHelperSigning
    public var commandTimeout: TimeInterval = 12
    public var terminationGrace: TimeInterval = 0.2
    let executableDirectories: [URL]
    let applicationDirectories: [URL]

    /// `executableDirectories` and `applicationDirectories` default to the
    /// fixed lists of ADR 0016; tests pass isolated ones.
    public init(
        homeDirectory: URL,
        helperURL: URL,
        backupDirectory: URL,
        brokerSocketPath: String,
        signing: CodexHelperSigning = .executable,
        executableDirectories: [URL]? = nil,
        applicationDirectories: [URL]? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.helperURL = helperURL
        self.backupDirectory = backupDirectory
        self.brokerSocketPath = brokerSocketPath
        self.signing = signing
        self.executableDirectories = executableDirectories ?? [
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
        ]
        self.applicationDirectories = applicationDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
    }

    public var configURL: URL { homeDirectory.appendingPathComponent(".copilot/mcp-config.json") }
    var settingsURL: URL { homeDirectory.appendingPathComponent(".copilot/settings.json") }

    /// Detects the surfaces, checks their versions and reads the entry. Never
    /// writes; with the CLI it also asks Copilot how it resolves `askkey`.
    /// See `CopilotMCPPlan.State` for what each state rests on: `.matching`
    /// comes from the user file, so Copilot's own view is only confirmed by
    /// `verify()`.
    public func plan() throws -> CopilotMCPPlan {
        let surface = try detect()
        return CopilotMCPPlan(installation: surface.installation, state: try inspect(surface).state)
    }

    /// Adds the entry when it is absent, then verifies it. An entry that does
    /// not verify is removed again; any conflict is left untouched.
    public func connect() throws -> CopilotMCPConnectionStatus {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        let surface = try detect()
        let inspection = try inspect(surface)
        switch inspection.state {
        case .different: throw CopilotMCPError.conflictingEntry
        case .disabled: throw CopilotMCPError.disabledEntry
        case .overridden: throw CopilotMCPError.overriddenEntry
        case .matching: return try verify(surface)
        case .absent: break
        }
        // A helper that verification would reject is never published.
        guard signing.isTrusted(helperURL) else { throw CopilotMCPError.untrustedHelper }
        let receipt = try write(adding: inspection.file)
        let status: CopilotMCPConnectionStatus
        do {
            status = try verify(surface)
            guard status.connected else { throw CopilotMCPError.verificationFailed(status.reason) }
        } catch {
            try undo(receipt)
            if case CopilotMCPError.cancelled = error { throw error }
            throw CopilotMCPError.verificationFailed(Self.verificationReason(for: error))
        }
        discardBackup(of: receipt)
        return status
    }

    public func verify() throws -> CopilotMCPConnectionStatus {
        try verify(detect())
    }

    /// Removes the entry only when it is exactly Ask Key's and not disabled.
    /// Needs neither the CLI nor VS Code. Returns false when there was none.
    @discardableResult
    public func uninstall() throws -> Bool {
        Self.mutationLock.lock()
        defer { Self.mutationLock.unlock() }
        let file = try readFile()
        switch file.entry {
        case .absent: return false
        case .different: throw CopilotMCPError.conflictingEntry
        case .matching: break
        }
        if try isDisabledInSettings() { throw CopilotMCPError.disabledEntry }
        let receipt = try write(removingFrom: file)
        discardBackup(of: receipt)
        return true
    }

    /// Restores the planned file after a failed verification.
    private func undo(_ receipt: ClientConfigFileWriter.Receipt) throws {
        do {
            try writer.rollback(receipt)
        } catch ClientConfigFileWriter.Failure.interveningWriter(let preserved) {
            throw CopilotMCPError.interveningWriter(preserved: preserved, backup: receipt.backup)
        } catch {
            throw CopilotMCPError.restoreFailed(backup: receipt.backup)
        }
        discardBackup(of: receipt)
    }

    private func discardBackup(of receipt: ClientConfigFileWriter.Receipt) {
        if let backup = receipt.backup { try? FileManager.default.removeItem(at: backup) }
    }

    /// The fixed reason of `CopilotMCPError.verificationFailed`: a failed
    /// status's own reason, or the error that stopped verification.
    static func verificationReason(for error: Error) -> String {
        switch error as? CopilotMCPError {
        case .verificationFailed(let reason)?: return reason
        case .timeout?: return "timeout"
        case .outputTooLarge?: return "output_too_large"
        case .invalidConfiguration?: return "invalid_configuration"
        case .unsafeConfiguration?: return "unsafe_configuration"
        default: return "process_failed"
        }
    }
}
