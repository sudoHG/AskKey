import Foundation
import AskKeyIntegrations
import AskKeySystem

struct CommandDiscoverySetupContext {
    let client: CommandDiscoveryClient
    let helper: URL
    let hook: CommandDiscoveryHookConfiguration
    let verifyHelper: () throws -> Void
}

/// Product setup for the command-hook discovery integrations used by Cursor,
/// Claude Code, Grok, GitHub Copilot and Antigravity. The command hook is independent from MCP: a healthy
/// existing connection is kept while discovery is repaired, and an unhealthy existing
/// MCP configuration is never overwritten by this flow.
enum CommandHookOnboardingSetup {
    static var reviewedHookDescription: String {
        appLocalized("Before the first direct SSH connection in a turn, ask the agent to check the credential catalog. Credential access still needs approval. If the catalog is unavailable or its callback is lost, the reminder stops blocking after 30 seconds without progress.")
    }

    /// What the reviewed hook does. Antigravity's is a reminder at the start
    /// of a session, not a check before SSH (ADR 0016, Option B).
    static func reviewedHookDescription(for client: AgentClient) -> String {
        client == .antigravity
            ? appLocalized("Each new Antigravity session starts with a reminder to check Ask Key before SSH.")
            : reviewedHookDescription
    }

    typealias VerifyHelper = () throws -> Void
    typealias HasMCPConfiguration = () throws -> Bool
    typealias IsMCPConnected = () throws -> Bool
    typealias PreviewMCP = () throws -> Void
    typealias ApplyMCP = () throws -> Void
    typealias RollbackMCP = () throws -> Void
    /// Whether the client itself turned Ask Key's hook off. The hook file
    /// reports that like any other edit; it is shown as discovery disabled.
    typealias HookTurnedOff = () -> Bool

    /// Thrown by `isMCPConnected` when the client's configuration or its own
    /// answer proves Ask Key's entry wrong, for example another command under
    /// `askkey`. The check still reads the hook and reports this failure in
    /// place of an unverified connection.
    struct ProvenEntryProblem: Error, Equatable {
        let failure: AgentOnboardingFailure
    }

    static func readiness(for plan: CommandDiscoveryHookPlan) -> CredentialDiscoveryReadiness {
        plan.changed ? .missing : .configured
    }

    static func check(
        client: AgentClient,
        hook: CommandDiscoveryHookConfiguration,
        plan: AgentOnboardingPlan,
        verifyHelper: @escaping VerifyHelper,
        hasMCPConfiguration: @escaping HasMCPConfiguration,
        isMCPConnected: @escaping IsMCPConnected,
        previewMCP: @escaping PreviewMCP,
        hookTurnedOff: @escaping HookTurnedOff = { false }
    ) throws -> AgentCheckReport {
        let configurationPresent: Bool
        do {
            configurationPresent = try hasMCPConfiguration()
        } catch {
            return try checkFailure(client: client, outcome: .notConfigured, error: error)
        }

        do {
            try verifyHelper()
        } catch {
            return try checkFailure(
                client: client,
                outcome: configurationPresent ? .existingConfigUnverified : .notConfigured,
                error: error
            )
        }

        let connected: Bool
        var unverified = AgentOnboardingFailure.verificationFailed
        do {
            connected = configurationPresent ? try isMCPConnected() : false
        } catch let problem as ProvenEntryProblem {
            connected = false
            unverified = problem.failure
        } catch {
            return try checkFailure(
                client: client,
                outcome: configurationPresent ? .existingConfigUnverified : .notConfigured,
                error: error
            )
        }

        let hookPlan: CommandDiscoveryHookPlan
        do {
            hookPlan = try hook.preview()
        } catch {
            return try checkFailure(
                client: client,
                outcome: connected ? .configuredUnverified
                    : (configurationPresent ? .existingConfigUnverified : .notConfigured),
                error: turnedOff(error, hookTurnedOff)
            )
        }
        let discovery = readiness(for: hookPlan)

        // A broken existing MCP setup is a separate repair problem. Do not
        // offer a plan that would write either the MCP or command-hook file.
        if configurationPresent && !connected {
            return AgentCheckReport(
                outcome: .existingConfigUnverified,
                targetSummary: client.rawValue,
                plan: nil,
                failure: unverified,
                discovery: discovery
            )
        }

        if !configurationPresent {
            do {
                try previewMCP()
            } catch {
                return try checkFailure(
                    client: client,
                    outcome: .notConfigured,
                    error: error,
                    discovery: discovery
                )
            }
        }

        if connected && !hookPlan.changed {
            return AgentCheckReport(
                outcome: .verifiedConnected,
                targetSummary: client.rawValue,
                plan: nil,
                failure: nil,
                discovery: .configured
            )
        }

        var proposed = plan
        proposed.configurationPresent = configurationPresent
        proposed.commandHookPlan = hookPlan
        proposed.scopeSummary = appLocalizedFormat(
            "Connect Ask Key to %@ and configure credential discovery before SSH.", client.rawValue
        )
        proposed.preconditionSummary = appLocalized("Configuration files are backed up before changes. If discovery setup fails, the verified MCP connection is kept. Start a new task after setup.")
        return AgentCheckReport(
            outcome: connected ? .configuredUnverified : .notConfigured,
            targetSummary: client.rawValue,
            plan: proposed,
            failure: nil,
            discovery: discovery
        )
    }

    static func apply(
        client: AgentClient,
        hook: CommandDiscoveryHookConfiguration,
        plan: AgentOnboardingPlan,
        verifyHelper: @escaping VerifyHelper,
        hasMCPConfiguration: @escaping HasMCPConfiguration,
        isMCPConnected: @escaping IsMCPConnected,
        applyMCP: @escaping ApplyMCP,
        rollbackMCP: @escaping RollbackMCP = {},
        applyVerifiesMCP: Bool = false,
        hookTurnedOff: @escaping HookTurnedOff = { false }
    ) throws -> AgentApplyReport {
        guard let frozen = plan.commandHookPlan else {
            throw AgentOnboardingFailure.planChanged
        }

        // Capability is checked at the write boundary too. A helper can be
        // replaced between review and confirmation, so the reviewed plan is
        // never enough on its own.
        do {
            try verifyHelper()
        } catch {
            return try applyFailure(
                client: client,
                error: error,
                changeStatus: .notWritten,
                discovery: .unavailable,
                outcome: plan.configurationPresent ? .existingConfigUnverified : .notConfigured
            )
        }

        let currentHookPlan: CommandDiscoveryHookPlan
        do {
            currentHookPlan = try hook.preview()
        } catch {
            return try applyFailure(
                client: client,
                error: turnedOff(error, hookTurnedOff),
                changeStatus: .notWritten,
                discovery: .unavailable,
                outcome: plan.configurationPresent ? .existingConfigUnverified : .notConfigured
            )
        }
        guard currentHookPlan == frozen else {
            return AgentApplyReport(
                outcome: plan.configurationPresent ? .existingConfigUnverified : .notConfigured,
                changeStatus: .notWritten,
                failure: .planChanged,
                targetSummary: client.rawValue,
                discovery: .unavailable
            )
        }

        let configurationPresent: Bool
        do {
            configurationPresent = try hasMCPConfiguration()
        } catch {
            return try applyFailure(
                client: client,
                error: error,
                changeStatus: .notWritten,
                discovery: .unavailable,
                outcome: plan.configurationPresent ? .existingConfigUnverified : .notConfigured
            )
        }
        guard configurationPresent == plan.configurationPresent else {
            return AgentApplyReport(
                outcome: plan.configurationPresent ? .existingConfigUnverified : .notConfigured,
                changeStatus: .notWritten,
                failure: .planChanged,
                targetSummary: client.rawValue,
                discovery: .unavailable
            )
        }

        if plan.configurationPresent {
            do {
                guard try isMCPConnected() else {
                    throw AgentOnboardingFailure.verificationFailed
                }
            } catch {
                return try applyFailure(
                    client: client,
                    error: error,
                    changeStatus: .notWritten,
                    discovery: readiness(for: frozen),
                    outcome: .existingConfigUnverified
                )
            }
        } else {
            try applyMCP()
            do {
                // CLI adapters can own verification and rollback as one
                // transaction. Do not run a second check outside that rollback.
                if !applyVerifiesMCP, try !isMCPConnected() {
                    throw AgentOnboardingFailure.verificationFailed
                }
            } catch {
                do {
                    try rollbackMCP()
                } catch {
                    return AgentApplyReport(
                        outcome: .notConfigured,
                        changeStatus: .restoreFailed,
                        failure: .restoreFailed,
                        targetSummary: client.rawValue,
                        discovery: .unavailable
                    )
                }
                if RestrictedProcessCancellation.current?() == true {
                    throw AgentOnboardingFailure.cancelled
                }
                return AgentApplyReport(
                    outcome: .notConfigured,
                    changeStatus: .restored,
                    failure: .from(error),
                    targetSummary: client.rawValue,
                    discovery: .unavailable
                )
            }
        }

        do {
            try hook.apply(plan: frozen)
            let hookIsPresent = try hook.hasExpectedHook()
            guard hookIsPresent else {
                throw AgentOnboardingFailure.discoverySetupFailed
            }
            let mcpConnectedAfterHook: Bool
            do {
                mcpConnectedAfterHook = try isMCPConnected()
            } catch {
                if RestrictedProcessCancellation.current?() == true {
                    return AgentApplyReport(
                        outcome: .configuredUnverified,
                        changeStatus: .verifiedAndKept,
                        failure: .discoverySetupCancelled,
                        targetSummary: client.rawValue,
                        discovery: .unavailable
                    )
                }
                return AgentApplyReport(
                    outcome: .configuredUnverified,
                    changeStatus: .verifiedAndKept,
                    failure: .verificationFailed,
                    targetSummary: client.rawValue,
                    discovery: .configured
                )
            }
            guard mcpConnectedAfterHook else {
                return AgentApplyReport(
                    outcome: .configuredUnverified,
                    changeStatus: .verifiedAndKept,
                    failure: .verificationFailed,
                    targetSummary: client.rawValue,
                    discovery: .configured
                )
            }
            return AgentApplyReport(
                outcome: .verifiedConnected,
                changeStatus: .verifiedAndKept,
                failure: nil,
                targetSummary: client.rawValue,
                discovery: .configured
            )
        } catch {
            if RestrictedProcessCancellation.current?() == true
                || (error as? AgentOnboardingFailure) == .cancelled {
                return AgentApplyReport(
                    outcome: .configuredUnverified,
                    changeStatus: .verifiedAndKept,
                    failure: .discoverySetupCancelled,
                    targetSummary: client.rawValue,
                    discovery: .unavailable
                )
            }
            if let restoreFailed = restoreFailedReport(client: client, error: error) {
                return restoreFailed
            }
            return AgentApplyReport(
                outcome: .configuredUnverified,
                changeStatus: .verifiedAndKept,
                failure: .discoverySetupFailed,
                targetSummary: client.rawValue,
                discovery: .unavailable
            )
        }
    }
}

extension CommandHookOnboardingSetup {
    /// The report for a hook change Ask Key could not undo, or nil for any
    /// other error. Files the writer kept go to the recovery notes; without
    /// a backup, the notes name the hook file instead of claiming one.
    static func restoreFailedReport(client: AgentClient, error: Error) -> AgentApplyReport? {
        let files: AgentRecoveryFiles?
        switch error as? CommandDiscoveryHookConfigurationError {
        case .rollbackFailed?:
            files = nil
        case .rollbackIncomplete(let file, let backup, let preserved)?:
            files = AgentRecoveryFiles(backup: backup, preserved: preserved, configuration: backup == nil ? file : nil)
        default:
            return nil
        }
        return AgentApplyReport(outcome: .configuredUnverified, changeStatus: .restoreFailed, failure: .restoreFailed,
                                targetSummary: client.rawValue, discovery: .unavailable, recoveryFiles: files)
    }
}

private extension CommandHookOnboardingSetup {
    /// A changed Claude Code hook, Copilot hook file or Antigravity hook
    /// member has its own copy instead of the name conflict it maps to elsewhere.
    /// A proven entry problem keeps the failure it names.
    static func failure(for error: Error, client: AgentClient) -> AgentOnboardingFailure {
        if let problem = error as? ProvenEntryProblem { return problem.failure }
        if client == .claudeCode || client == .copilot || client == .antigravity,
           (error as? CommandDiscoveryHookConfigurationError) == .customHookMismatch {
            return .customDiscoveryHook
        }
        return .from(error)
    }

    static func turnedOff(_ error: Error, _ hookTurnedOff: HookTurnedOff) -> Error {
        guard (error as? CommandDiscoveryHookConfigurationError) == .customHookMismatch,
              hookTurnedOff() else { return error }
        return CommandDiscoveryHookConfigurationError.hooksDisabled
    }

    static func applyFailure(
        client: AgentClient,
        error: Error,
        changeStatus: AgentChangeStatus,
        discovery: CredentialDiscoveryReadiness?,
        outcome: AgentKnownOutcome
    ) throws -> AgentApplyReport {
        if RestrictedProcessCancellation.current?() == true {
            throw AgentOnboardingFailure.cancelled
        }
        return AgentApplyReport(
            outcome: outcome,
            changeStatus: changeStatus,
            failure: failure(for: error, client: client),
            targetSummary: client.rawValue,
            discovery: (error as? CommandDiscoveryHookConfigurationError) == .hooksDisabled ? .disabled : discovery
        )
    }

    static func checkFailure(
        client: AgentClient,
        outcome: AgentKnownOutcome,
        error: Error,
        discovery: CredentialDiscoveryReadiness = .unavailable
    ) throws -> AgentCheckReport {
        if RestrictedProcessCancellation.current?() == true {
            throw AgentOnboardingFailure.cancelled
        }
        return AgentCheckReport(
            outcome: outcome,
            targetSummary: client.rawValue,
            plan: nil,
            failure: failure(for: error, client: client),
            discovery: (error as? CommandDiscoveryHookConfigurationError) == .hooksDisabled ? .disabled : discovery
        )
    }
}
