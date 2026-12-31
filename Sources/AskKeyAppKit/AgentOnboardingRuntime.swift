import Foundation
import AskKeyIntegrations
import AskKeySystem

package enum AgentOnboardingRuntime {
    static func liveOperations(
        connector: AgentClientConnector = AgentClientConnector(),
        authenticate: @escaping @MainActor @Sendable () async -> AgentAuthenticationOutcome,
        revalidateWriteSession: @escaping @MainActor @Sendable () async -> Bool = { true }
    ) -> AgentOnboardingOperations {
        var operations = boundOperations(
            runCheck: { try connector.check($0) },
            runApply: { try connector.apply($0, plan: $1) },
            authenticate: authenticate,
            revalidateWriteSession: revalidateWriteSession
        )
        operations.look = { client in
            await Task.detached(priority: .userInitiated) { connector.look(client) }.value
        }
        return operations
    }

    package static func boundOperations(
        runCheck: @escaping @Sendable (AgentClient) throws -> AgentCheckReport,
        runApply: @escaping @Sendable (AgentClient, AgentOnboardingPlan) throws -> AgentApplyReport,
        authenticate: @escaping @MainActor @Sendable () async -> AgentAuthenticationOutcome,
        revalidateWriteSession: @escaping @MainActor @Sendable () async -> Bool = { true }
    ) -> AgentOnboardingOperations {
        AgentOnboardingOperations(
            check: { client, cancellation in
                try await Task.detached {
                    try RestrictedProcessCancellation.withValue({ cancellation.isCancelled }) {
                        if cancellation.isCancelled { throw AgentOnboardingFailure.cancelled }
                        do {
                            return try runCheck(client)
                        } catch {
                            throw mappedCheckError(error, cancelled: cancellation.isCancelled)
                        }
                    }
                }.value
            },
            apply: { client, plan, cancellation in
                try await Task.detached {
                    try RestrictedProcessCancellation.withValue({ cancellation.isCancelled }) {
                        if cancellation.isCancelled { throw AgentOnboardingFailure.cancelled }
                        return try runApply(client, plan)
                    }
                }.value
            },
            authenticate: authenticate,
            revalidateWriteSession: revalidateWriteSession
        )
    }

    private static func mappedCheckError(_ error: Error, cancelled: Bool) -> Error {
        if cancelled { return AgentOnboardingFailure.cancelled }
        return error
    }

}

extension AgentClientConnector {
    func check(_ client: AgentClient) throws -> AgentCheckReport {
        try throwIfCheckCancelled()
        let report: AgentCheckReport
        switch client {
        case .claudeCode:
            report = try checkClaude()
        case .codex:
            report = try checkCodex()
        case .cursor:
            report = try checkCursor()
        case .grok:
            report = try checkGrok()
        case .copilot:
            report = try checkCopilot()
        case .antigravity:
            report = try checkAntigravity()
        case .opencode:
            report = try checkOpenCode()
        }
        try throwIfCheckCancelled()
        return report
    }

    private func throwIfCheckCancelled() throws {
        if RestrictedProcessCancellation.current?() == true {
            throw AgentOnboardingFailure.cancelled
        }
    }

    func apply(_ client: AgentClient, plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        if !plan.verifiesOnly, !plan.configurationPresent, try hasAskKeyConfiguration(client) {
            throw AgentOnboardingFailure.planChanged
        }
        if plan.verifiesOnly {
            let report = try check(client)
            return AgentApplyReport(
                outcome: report.outcome,
                changeStatus: .notWritten,
                failure: report.failure ?? (report.outcome == .verifiedConnected
                    ? nil : .verificationFailed),
                targetSummary: report.targetSummary,
                discovery: report.discovery
            )
        }
        switch client {
        case .claudeCode:
            return try applyClaude(plan: plan)
        case .codex:
            return try applyCodex(plan: plan)
        case .cursor:
            return try applyCursor(plan: plan)
        case .grok:
            return try applyGrok(plan: plan)
        case .copilot:
            return try applyCopilot(plan: plan)
        case .antigravity:
            return try applyAntigravity(plan: plan)
        case .opencode:
            return try applyOpenCode(plan: plan)
        }
    }

    private func hasAskKeyConfiguration(_ client: AgentClient) throws -> Bool {
        switch client {
        case .claudeCode:
            return try claudeConfigurationPresent(claudeAdapter())
        case .codex:
            return try codexAdapter().hasConfiguration()
        case .cursor:
            return try cursorAdapter().hasConfiguration()
        case .grok:
            return try grokAdapter().hasConfiguration()
        case .copilot:
            return try Self.copilotConfigurationPresent(copilotAdapter())
        case .antigravity:
            return try Self.antigravityConfigurationPresent(antigravityAdapter().plan())
        case .opencode:
            return try Self.openCodeConfigurationPresent(openCodeAdapter().plan())
        }
    }

    private func checkCodex() throws -> AgentCheckReport {
        try CodexOnboardingSetup.check(
            mcp: codexAdapter(useNativeConfiguration: true),
            hook: codexDiscoveryConfiguration(),
            native: codexNativeHooks(),
            plan: localPlan(for: .codex)
        )
    }

    private func claudeConfigurationPresent(_ adapter: ClaudeCodeMCPAdapter) throws -> Bool {
        switch try adapter.plan().state {
        case .absent: return false
        case .matching: return true
        case .different: throw ClaudeCodeMCPError.conflictingEntry
        case .scopeConflict: throw ClaudeCodeMCPError.conflictingScope
        }
    }

    private func checkClaude() throws -> AgentCheckReport {
        let adapter = try claudeAdapter()
        let context = try commandDiscoveryContext(for: .claudeCode)
        return try CommandHookOnboardingSetup.check(
            client: .claudeCode,
            hook: context.hook,
            plan: localPlan(for: .claudeCode),
            verifyHelper: context.verifyHelper,
            hasMCPConfiguration: { try claudeConfigurationPresent(adapter) },
            isMCPConnected: { try adapter.verify().connected },
            previewMCP: { _ = try adapter.plan() }
        )
    }

    private func applyClaude(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .claudeCode) {
            do {
                let adapter = try claudeAdapter()
                let context = try commandDiscoveryContext(for: .claudeCode)
                return try CommandHookOnboardingSetup.apply(
                    client: .claudeCode,
                    hook: context.hook,
                    plan: plan,
                    verifyHelper: context.verifyHelper,
                    hasMCPConfiguration: { try claudeConfigurationPresent(adapter) },
                    isMCPConnected: { try adapter.verify().connected },
                    applyMCP: {
                        guard try adapter.connect().connected else {
                            throw ClaudeCodeMCPError.verificationFailed("client_disconnected")
                        }
                    },
                    applyVerifiesMCP: true
                )
            } catch let error as ClaudeCodeMCPError {
                var report = applyFailure(error, plan: plan)
                report.changeStatus = .notWritten
                // Ordinary verification failures are rolled back by connect().
                // A timed-out add is only re-inspected, never blindly removed.
                if case .writeTimedOut(let outcome) = error {
                    report.changeStatus = AgentChangeStatus(outcome)
                    report.outcome = outcome == .written ? .configuredUnverified : .notConfigured
                }
                if case .verificationFailed = error { report.changeStatus = .restored }
                if case .rollbackFailed = error { report.changeStatus = .restoreFailed }
                return report
            }
        }
    }

    private func checkCursor() throws -> AgentCheckReport {
        guard isInstalled(.cursor) else { throw AgentOnboardingFailure.cliMissing }
        let adapter = try cursorAdapter()
        let context = try commandDiscoveryContext(for: .cursor)
        return try CommandHookOnboardingSetup.check(
            client: .cursor,
            hook: context.hook,
            plan: localPlan(for: .cursor),
            verifyHelper: context.verifyHelper,
            hasMCPConfiguration: { try adapter.hasConfiguration() },
            isMCPConnected: { try Self.cursorConnected(adapter.status()) },
            previewMCP: { _ = try adapter.preview() }
        )
    }

    /// Cursor's check of an existing entry. An `askkey` entry in `mcp.json`
    /// with another command or other arguments is read from the file; a
    /// helper, protocol or Broker problem stays an unverified connection.
    static func cursorConnected(_ status: CursorMCPConnectionStatus) throws -> Bool {
        guard status.configReady else {
            throw CommandHookOnboardingSetup.ProvenEntryProblem(failure: .nameConflict)
        }
        return status.connected
    }

    private func checkGrok() throws -> AgentCheckReport {
        guard isInstalled(.grok) else { throw AgentOnboardingFailure.cliMissing }
        let adapter = try grokAdapter()
        if try !adapter.hasConfiguration() && !adapter.usableCLI() { throw AgentOnboardingFailure.cliMissing }
        let context = try commandDiscoveryContext(for: .grok)
        return try CommandHookOnboardingSetup.check(
            client: .grok,
            hook: context.hook,
            plan: localPlan(for: .grok),
            verifyHelper: context.verifyHelper,
            hasMCPConfiguration: { try adapter.hasConfiguration() },
            isMCPConnected: { try Self.grokConnected(adapter.status()) },
            previewMCP: { _ = try adapter.preview() }
        )
    }

    /// Grok CLI's check of an existing entry. A `[mcp_servers.askkey]` table
    /// with a `url` or with another command is read from the user file.
    /// A failed read or unsupported table spelling remains inconclusive.
    static func grokConnected(_ status: GrokCLIConnectResult) throws -> Bool {
        if status.reason == "remote_connector" || status.reason == "command_mismatch" {
            throw CommandHookOnboardingSetup.ProvenEntryProblem(failure: .nameConflict)
        }
        return status.connected
    }

    private func applyCodex(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .codex) {
            do {
                return try CodexOnboardingSetup.apply(
                    mcp: codexAdapter(useNativeConfiguration: true),
                    hook: codexDiscoveryConfiguration(),
                    native: codexNativeHooks(), plan: plan
                )
            } catch let error as CodexUserMCPError {
                return applyFailure(error, plan: plan)
            }
        }
    }

    private func applyCursor(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .cursor) {
            do {
                let adapter = try cursorAdapter()
                let context = try commandDiscoveryContext(for: .cursor)
                return try CommandHookOnboardingSetup.apply(
                    client: .cursor,
                    hook: context.hook,
                    plan: plan,
                    verifyHelper: context.verifyHelper,
                    hasMCPConfiguration: { try adapter.hasConfiguration() },
                    isMCPConnected: { try adapter.status().connected },
                    applyMCP: { _ = try adapter.apply() },
                    rollbackMCP: { try adapter.rollback() }
                )
            } catch let error as CursorMCPError {
                return applyFailure(error, plan: plan)
            }
        }
    }

    private func applyGrok(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .grok) {
            do {
                let adapter = try grokAdapter()
                guard try adapter.usableCLI() else { throw AgentOnboardingFailure.cliMissing }
                let context = try commandDiscoveryContext(for: .grok)
                return try CommandHookOnboardingSetup.apply(
                    client: .grok,
                    hook: context.hook,
                    plan: plan,
                    verifyHelper: context.verifyHelper,
                    hasMCPConfiguration: { try adapter.hasConfiguration() },
                    isMCPConnected: { try adapter.status().connected },
                    applyMCP: { _ = try adapter.connect() }
                )
            } catch let error as GrokCLIAdapterError {
                return applyFailure(error, plan: plan)
            }
        }
    }

    func applyFailure(_ error: Error, plan: AgentOnboardingPlan) -> AgentApplyReport {
        let failure = AgentOnboardingFailure.from(error)
        let change: AgentChangeStatus
        switch failure {
        case .restoreFailed: change = .restoreFailed
        default: change = failure == .verificationFailed ? .restored : .notWritten
        }
        return AgentApplyReport(
            outcome: .notConfigured,
            changeStatus: change,
            failure: failure,
            targetSummary: plan.targetIdentity
        )
    }

    func localPlan(for client: AgentClient) -> AgentOnboardingPlan {
        AgentOnboardingPlan(
            client: client,
            createdAt: Date(),
            targetIdentity: client.rawValue,
            scopeSummary: appLocalizedFormat(
                "Add Ask Key for the current user of %@. Other connections stay as they are. A backup is created first.",
                client.rawValue
            ),
            configurationPresent: false,
            verifiesOnly: false,
            preconditionSummary: appLocalized("If verification fails, Ask Key restores the original settings.")
        )
    }
}
