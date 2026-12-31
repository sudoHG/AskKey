import Foundation
import AskKeyIntegrations

enum AgentOnboardingPhase: String, Equatable, Sendable {
    case idle
    case explanation
    case checking
    case readyToConfirm
    case completed
    case needsAction
    case authenticating
    case applying
    case verifying
    case rolledBack
    case recoveryRequired

    var isReadonlyInFlight: Bool { self == .checking }
    var isWriteInFlight: Bool {
        self == .authenticating || self == .applying || self == .verifying
    }
    var isInFlight: Bool { isReadonlyInFlight || isWriteInFlight }
}

enum AgentChangeStatus: String, Equatable, Sendable {
    case notWritten
    case writtenUnverified
    case uncertain
    case verifiedAndKept
    case restored
    case restoreFailed

    init(_ outcome: ClaudeCodeMCPWriteOutcome) {
        switch outcome {
        case .written: self = .writtenUnverified
        case .notWritten: self = .notWritten
        case .uncertain: self = .uncertain
        }
    }
}

package enum AgentKnownOutcome: String, Equatable, Sendable {
    case notConfigured
    case configuredUnverified
    case verifiedConnected
    case existingConfigUnverified
}

struct AgentLastKnownResult: Equatable, Sendable {
    var outcome: AgentKnownOutcome
    var checkedAt: Date
    var targetSummary: String
    var discovery: CredentialDiscoveryReadiness? = nil
}

package enum CredentialDiscoveryReadiness: Equatable, Sendable {
    case enabled, configured, missing, disabled, untrusted, unavailable
    /// The client has no reminder before SSH by design (ADR 0016, OpenCode
    /// Option B). Only a client without a discovery hook accepts it as ready.
    case notOffered
}

package enum AgentOnboardingFailure: Error, Equatable, Sendable {
    case cancelled
    case permissionDenied
    case unsupportedVersion
    case nameConflict
    case unsafeConfig
    case illegalConfig
    /// Ask Key read the client's configuration file and its structure is
    /// invalid, for example Cursor's `mcpServers` is not an object. Shown
    /// like `illegalConfig`.
    case malformedConfig
    case helperMismatch
    case brokerUnavailable
    case verificationFailed
    case restoreFailed
    case cliMissing
    case timedOut
    case claudeWriteTimedOut(ClaudeCodeMCPWriteOutcome)
    case communicationFailed
    case planChanged
    case discoverySetupFailed
    case discoverySetupCancelled
    case hooksDisabled
    case customDiscoveryHook
    /// The client lists Ask Key's entry as turned off; it was left as it is.
    case entryDisabled
    /// Another configuration of the client takes precedence over Ask Key's entry.
    case entryOverridden
    /// The client's resolved configuration has no askkey entry although the
    /// file Ask Key edits holds Ask Key's entry (OpenCode `client_mismatch`).
    /// Shown like `verificationFailed`.
    case entryNotLoaded
    /// OpenCode has both `opencode.json` and `opencode.jsonc`, and Ask Key
    /// cannot tell which one to edit.
    case ambiguousConfiguration
}

/// Files a failed restore kept for the user, named in the recovery notes.
struct AgentRecoveryFiles: Equatable, Sendable {
    /// The backup of the original settings.
    var backup: URL?
    /// The version another program saved while Ask Key swapped the file.
    var preserved: URL?
    /// The client's configuration file, named when there is no backup
    /// because Ask Key created that file.
    var configuration: URL?
}

package enum AgentAuthenticationOutcome: Equatable, Sendable {
    case confirmed
    case cancelled
    case failed
}

final class AgentCheckCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

package struct AgentOnboardingPlan: Equatable, Sendable {
    var client: AgentClient
    var createdAt: Date
    var targetIdentity: String
    var scopeSummary: String
    var configurationPresent: Bool
    var verifiesOnly: Bool
    var preconditionSummary: String
    var backsUpSettings = false
    var codexHookPlan: CodexDiscoveryHookPlan? = nil
    var commandHookPlan: CommandDiscoveryHookPlan? = nil
    /// The Antigravity MCP file as the check read it; `connect` writes only over that file.
    var antigravityMCPPlan: AntigravityMCPPlan? = nil
    /// The OpenCode file as the check read it; `connect` writes only over that file.
    var openCodeMCPPlan: OpenCodeMCPPlan? = nil
}

package struct AgentCheckReport: Equatable, Sendable {
    var outcome: AgentKnownOutcome
    var targetSummary: String
    var plan: AgentOnboardingPlan?
    var failure: AgentOnboardingFailure?
    var discovery: CredentialDiscoveryReadiness? = nil

    package init(outcome: AgentKnownOutcome, targetSummary: String,
                 plan: AgentOnboardingPlan?, failure: AgentOnboardingFailure?,
                 discovery: CredentialDiscoveryReadiness? = nil) {
        self.outcome = outcome
        self.targetSummary = targetSummary
        self.plan = plan
        self.failure = failure
        self.discovery = discovery
    }
}

package struct AgentApplyReport: Equatable, Sendable {
    var outcome: AgentKnownOutcome
    var changeStatus: AgentChangeStatus
    var failure: AgentOnboardingFailure?
    var targetSummary: String
    var discovery: CredentialDiscoveryReadiness? = nil
    var recoveryFiles: AgentRecoveryFiles? = nil
}

struct AgentOnboardingAttempt: Equatable, Sendable {
    var phase: AgentOnboardingPhase
    var failure: AgentOnboardingFailure?
    var changeStatus: AgentChangeStatus
    var message: String
    var recoveryFiles: AgentRecoveryFiles? = nil

    static let idle = AgentOnboardingAttempt(
        phase: .idle,
        failure: nil,
        changeStatus: .notWritten,
        message: ""
    )
}

struct AgentClientOnboardingSession: Equatable, Sendable {
    var settings: AgentSettingsLook?
    var checkedStatus: AgentAccessStatus?
    var pendingSettings: AgentSettingsLook?
    var lastKnownResult: AgentLastKnownResult?
    var attempt: AgentOnboardingAttempt
    var operationID: UUID?
    var plan: AgentOnboardingPlan?

    static let idle = AgentClientOnboardingSession(
        lastKnownResult: nil,
        attempt: .idle,
        operationID: nil,
        plan: nil
    )
}

package struct AgentOnboardingOperations: Sendable {
    var look: (@Sendable (AgentClient) async -> AgentSettingsLook)?
    var check: @Sendable (AgentClient, AgentCheckCancellation) async throws -> AgentCheckReport
    var apply: @Sendable (AgentClient, AgentOnboardingPlan, AgentCheckCancellation) async throws -> AgentApplyReport
    var authenticate: @MainActor @Sendable () async -> AgentAuthenticationOutcome
    var revalidateWriteSession: @MainActor @Sendable () async -> Bool

    init(
        check: @escaping @Sendable (AgentClient, AgentCheckCancellation) async throws -> AgentCheckReport,
        apply: @escaping @Sendable (AgentClient, AgentOnboardingPlan, AgentCheckCancellation) async throws -> AgentApplyReport,
        authenticate: @escaping @MainActor @Sendable () async -> AgentAuthenticationOutcome,
        revalidateWriteSession: @escaping @MainActor @Sendable () async -> Bool = { true }
    ) {
        self.check = check
        self.apply = apply
        self.authenticate = authenticate
        self.revalidateWriteSession = revalidateWriteSession
    }

    static let inactive = AgentOnboardingOperations(
        check: { _, _ in
            AgentCheckReport(outcome: .notConfigured, targetSummary: "", plan: nil, failure: nil)
        },
        apply: { _, _, _ in
            AgentApplyReport(
                outcome: .notConfigured,
                changeStatus: .notWritten,
                failure: .cancelled,
                targetSummary: ""
            )
        },
        authenticate: { .cancelled }
    )
}

extension CredentialDiscoveryReadiness {
    /// A discovery state the check read from the client that is not ready.
    var isObservedGap: Bool {
        switch self {
        case .disabled, .missing, .untrusted: return true
        case .enabled, .configured, .unavailable, .notOffered: return false
        }
    }
}

extension AgentCheckReport {
    /// Whether this check replaces the row's earlier result. A check without
    /// a failure always does. A failed check does when its failure is
    /// definitive, or when it read a discovery state that is not ready next
    /// to a transient failure: Codex reads its hook state before a Broker
    /// outage fails the MCP check, and that hook state is proven.
    var replacesLastKnownResult: Bool {
        guard let failure else { return true }
        return failure.isDefinitiveCheckResult || discovery?.isObservedGap == true
    }

    /// The result this check leaves. A definitive failure means Ask Key found
    /// a configuration it does not accept, so it is never "not configured".
    func lastKnownResult(checkedAt: Date) -> AgentLastKnownResult {
        let found = failure?.isDefinitiveCheckResult == true && outcome == .notConfigured
        return AgentLastKnownResult(outcome: found ? .existingConfigUnverified : outcome, checkedAt: checkedAt,
                                    targetSummary: targetSummary, discovery: discovery)
    }
}

extension AgentOnboardingFailure {
    /// Whether a failed check proves the client's configuration state wrong:
    /// Ask Key's entry is turned off, overridden, in conflict or not loaded,
    /// the file's structure is invalid, or the discovery hook is disabled or
    /// customized. Checking again gives the same answer until the user
    /// changes the configuration, so the result replaces an earlier success.
    /// Every other failure is inconclusive (a timeout, a failed process,
    /// unreadable output, a size limit, the helper or Broker unavailable, a
    /// state the check could not confirm) and keeps the last result. The
    /// switch is exhaustive so that a new failure has to be classified here.
    var isDefinitiveCheckResult: Bool {
        switch self {
        case .entryDisabled, .entryOverridden, .entryNotLoaded, .nameConflict, .malformedConfig,
             .hooksDisabled, .customDiscoveryHook:
            return true
        case .cancelled, .permissionDenied, .unsupportedVersion, .unsafeConfig, .illegalConfig,
             .helperMismatch, .brokerUnavailable, .verificationFailed, .restoreFailed, .cliMissing,
             .timedOut, .claudeWriteTimedOut, .communicationFailed, .planChanged,
             .discoverySetupFailed, .discoverySetupCancelled, .ambiguousConfiguration:
            return false
        }
    }

    static func from(_ error: Error) -> AgentOnboardingFailure {
        if let failure = error as? AgentOnboardingFailure { return failure }
        if let error = error as? ClaudeCodeMCPError {
            switch error {
            case .missingExecutable: return .cliMissing
            case .unsupportedVersion, .unsupportedCLI: return .unsupportedVersion
            case .unreadableConfiguration: return .illegalConfig
            case .conflictingEntry, .conflictingScope: return .nameConflict
            case .configurationChanged: return .planChanged
            case .rollbackFailed: return .restoreFailed
            case .cancelled: return .cancelled
            case .timeout: return .timedOut
            case .writeTimedOut(let outcome): return .claudeWriteTimedOut(outcome)
            case .outputTooLarge, .processFailed: return .communicationFailed
            case .addFailed: return .verificationFailed
            case .verificationFailed(let reason):
                if reason.hasPrefix("helper_") { return .helperMismatch }
                if reason.hasPrefix("broker_") { return .brokerUnavailable }
                return .verificationFailed
            }
        }
        if let error = error as? CodexNativeHookClientError {
            switch error {
            case .cliMissing: return .cliMissing
            case .userHomeMismatch, .unsafeConfiguration: return .unsafeConfig
            case .unsupported: return .unsupportedVersion
            case .configurationChanged: return .planChanged
            case .verificationFailed: return .verificationFailed
            case .writeOutcomeUnknown: return .discoverySetupFailed
            case .cancelled: return .cancelled
            case .timedOut: return .timedOut
            case .invalidResponse, .communicationFailed: return .communicationFailed
            }
        }
        if let error = error as? CodexDiscoveryHookConfigurationError {
            switch error {
            case .unsafeHooksFile, .unsafeBackupDirectory: return .unsafeConfig
            case .invalidHooksFile, .fileTooLarge: return .illegalConfig
            case .multipleExpectedHooks, .customHookMismatch: return .nameConflict
            case .concurrentModification: return .planChanged
            case .rollbackFailed, .restoreConflict: return .restoreFailed
            case .backupFailed, .writeFailed: return .verificationFailed
            }
        }
        if let error = error as? CodexUserMCPError {
            switch error {
            case .unsafeConfigFile: return .unsafeConfig
            case .illegalConfig: return .illegalConfig
            case .unknownCodexVersion: return .unsupportedVersion
            case .rollbackFailed: return .restoreFailed
            case .connectionFailed(let reason):
                if reason == "helper" || reason == "version" { return .helperMismatch }
                if reason == "broker" { return .brokerUnavailable }
                return .verificationFailed
            }
        }
        if let error = error as? CommandDiscoveryIntegrationError {
            switch error {
            case .helperUnsupported: return .helperMismatch
            }
        }
        if let error = error as? CommandDiscoveryHookConfigurationError {
            switch error {
            case .unsafeHooksFile, .unsafeBackupDirectory: return .unsafeConfig
            case .invalidHooksFile, .invalidExpectedHooks, .fileTooLarge: return .illegalConfig
            case .multipleExpectedHooks, .customHookMismatch, .ownedFileConflict: return .nameConflict
            case .hooksDisabled: return .hooksDisabled
            case .concurrentModification: return .planChanged
            case .rollbackFailed, .rollbackIncomplete: return .restoreFailed
            case .backupFailed, .writeFailed: return .verificationFailed
            }
        }
        if let error = error as? CopilotMCPError {
            switch error {
            case .notInstalled: return .cliMissing
            case .unsupportedVersion: return .unsupportedVersion
            case .unsafeConfiguration, .writeFailed: return .unsafeConfig
            case .invalidConfiguration: return .illegalConfig
            case .untrustedHelper: return .helperMismatch
            case .conflictingEntry: return .nameConflict
            case .disabledEntry: return .entryDisabled
            case .overriddenEntry: return .entryOverridden
            case .configurationChanged: return .planChanged
            case .interveningWriter, .restoreFailed: return .restoreFailed
            case .cancelled: return .cancelled
            case .timeout: return .timedOut
            case .outputTooLarge, .processFailed: return .communicationFailed
            case .verificationFailed(let reason):
                if reason.hasPrefix("helper_") { return .helperMismatch }
                if reason.hasPrefix("broker_") { return .brokerUnavailable }
                if reason == "entry_disabled" { return .entryDisabled }
                if reason == "entry_overridden" { return .entryOverridden }
                return .verificationFailed
            }
        }
        if let error = error as? AntigravityMCPError {
            switch error {
            case .notInstalled: return .cliMissing
            case .unsupportedVersion, .unsupportedCLI: return .unsupportedVersion
            case .unsafeConfiguration, .writeFailed: return .unsafeConfig
            case .invalidConfiguration: return .illegalConfig
            case .conflictingEntry: return .nameConflict
            case .disabledEntry: return .entryDisabled
            case .configurationChanged: return .planChanged
            case .interveningWriter, .restoreFailed, .failedKeepingBackup, .rollbackFailed: return .restoreFailed
            case .cancelled: return .cancelled
            case .timeout: return .timedOut
            case .outputTooLarge, .processFailed: return .communicationFailed
            case .verificationFailed(let reason):
                if reason.hasPrefix("helper_") { return .helperMismatch }
                if reason.hasPrefix("broker_") { return .brokerUnavailable }
                if reason == "configuration_disabled" { return .entryDisabled }
                if reason == "configuration_conflict" { return .nameConflict }
                return .verificationFailed
            }
        }
        if let error = error as? OpenCodeMCPError {
            switch error {
            case .notInstalled: return .cliMissing
            case .unsupportedVersion: return .unsupportedVersion
            case .unsafeConfiguration, .writeFailed: return .unsafeConfig
            case .invalidConfiguration: return .illegalConfig
            case .ambiguousConfiguration: return .ambiguousConfiguration
            case .conflictingEntry, .duplicateEntry: return .nameConflict
            case .disabledEntry: return .entryDisabled
            case .configurationChanged: return .planChanged
            case .interveningWriter, .restoreFailed, .failedKeepingBackup, .rollbackFailed: return .restoreFailed
            case .cancelled: return .cancelled
            case .timeout: return .timedOut
            case .outputTooLarge, .processFailed: return .communicationFailed
            case .verificationFailed(let reason):
                if reason.hasPrefix("helper_") { return .helperMismatch }
                if reason.hasPrefix("broker_") { return .brokerUnavailable }
                if reason == "configuration_disabled" { return .entryDisabled }
                if reason == "configuration_conflict" { return .nameConflict }
                // System, managed or another higher-precedence configuration resolves `askkey` differently.
                if reason == "client_override" { return .entryOverridden }
                // `debug config` resolved the configuration and `askkey` is not in it.
                if reason == "client_mismatch" { return .entryNotLoaded }
                if reason == "client_unreadable" { return .communicationFailed }
                return .verificationFailed
            }
        }
        if let error = error as? CursorMCPError {
            switch error {
            case .unsafeFile: return .unsafeConfig
            // Unparsable JSON, a root that is not an object, or `mcpServers` that is not one.
            case .invalidJSON: return .malformedConfig
            case .rollbackFailed: return .restoreFailed
            case .replaceFailed, .readbackFailed, .backupCleanupFailed: return .verificationFailed
            }
        }
        if let error = error as? GrokCLIAdapterError {
            switch error {
            case .unsafeConfig: return .unsafeConfig
            case .invalidConfig: return .illegalConfig
            case .unsupportedClient: return .unsupportedVersion
            case .rollbackFailed: return .restoreFailed
            case .verificationFailed(let reason):
                if reason.contains("helper") { return .helperMismatch }
                if reason.contains("broker") { return .brokerUnavailable }
                return .verificationFailed
            case .backupCleanupFailed, .diagnosticsCleanupFailed: return .verificationFailed
            }
        }
        return .verificationFailed
    }
}
