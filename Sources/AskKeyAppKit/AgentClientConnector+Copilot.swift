import Foundation
import AskKeyBroker
import AskKeyIntegrations

/// GitHub Copilot (ADR 0016): the MCP entry in `~/.copilot/mcp-config.json`
/// and the owned discovery hook `~/.copilot/hooks/askkey-discovery.json`.
/// Connecting runs the adapter, which verifies its own write and removes it
/// again when verification fails, then writes the hook, as for Claude Code.
extension AgentClientConnector {
    func copilotAdapter() throws -> CopilotMCPAdapter {
        CopilotMCPAdapter(
            homeDirectory: home,
            helperURL: try resolvedHelperURL(),
            backupDirectory: supportDirectory
                .appendingPathComponent("client-backups/\(AgentClient.copilot.proofID)", isDirectory: true),
            brokerSocketPath: BrokerConfiguration.socketURL.path,
            signing: isolatedSigning
        )
    }

    /// Whether the user file holds exactly Ask Key's entry. Every other
    /// `askkey` entry is reported and left untouched.
    static func copilotConfigurationPresent(_ adapter: CopilotMCPAdapter) throws -> Bool {
        switch try adapter.plan().state {
        case .absent: return false
        case .matching: return true
        case .different: throw CopilotMCPError.conflictingEntry
        case .disabled: throw CopilotMCPError.disabledEntry
        case .overridden: throw CopilotMCPError.overriddenEntry
        }
    }

    /// The adapter's check of the entry, keeping a helper or Broker reason.
    /// Copilot's own answer that it has no `askkey` server, while the user
    /// file holds Ask Key's entry, proves the entry is not loaded; a
    /// different or unreadable answer stays an unverified connection.
    static func copilotConnected(_ adapter: CopilotMCPAdapter) throws -> Bool {
        try copilotConnected(adapter.verify())
    }

    static func copilotConnected(_ status: CopilotMCPConnectionStatus) throws -> Bool {
        if status.reason == "entry_not_loaded" {
            throw CommandHookOnboardingSetup.ProvenEntryProblem(failure: .entryNotLoaded)
        }
        return try verified(connected: status.connected, reason: status.reason) {
            CopilotMCPError.verificationFailed($0)
        }
    }

    func checkCopilot() throws -> AgentCheckReport {
        let adapter = try copilotAdapter()
        let context = try commandDiscoveryContext(for: .copilot)
        return try CommandHookOnboardingSetup.check(
            client: .copilot,
            hook: context.hook,
            plan: localPlan(for: .copilot),
            verifyHelper: context.verifyHelper,
            hasMCPConfiguration: { try Self.copilotConfigurationPresent(adapter) },
            isMCPConnected: { try Self.copilotConnected(adapter) },
            // The presence check already ran `plan()`, which detects,
            // preflights and inspects without writing.
            previewMCP: {}
        )
    }

    func applyCopilot(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .copilot) {
            do {
                let adapter = try copilotAdapter()
                let context = try commandDiscoveryContext(for: .copilot)
                return try CommandHookOnboardingSetup.apply(
                    client: .copilot,
                    hook: context.hook,
                    plan: plan,
                    verifyHelper: context.verifyHelper,
                    hasMCPConfiguration: { try Self.copilotConfigurationPresent(adapter) },
                    isMCPConnected: { try Self.copilotConnected(adapter) },
                    applyMCP: {
                        let status = try adapter.connect()
                        guard status.connected else { throw CopilotMCPError.verificationFailed(status.reason) }
                    },
                    applyVerifiesMCP: true
                )
            } catch let error as CopilotMCPError {
                return copilotApplyFailure(error, plan: plan)
            }
        }
    }

    /// `connect()` removes an entry that did not verify. A restore that
    /// failed, or another writer saving at the same time, keeps files the
    /// recovery notes point to.
    func copilotApplyFailure(_ error: CopilotMCPError, plan: AgentOnboardingPlan) -> AgentApplyReport {
        var report = applyFailure(error, plan: plan)
        switch error {
        case .verificationFailed:
            report.changeStatus = .restored
        case .restoreFailed(let backup):
            report.changeStatus = .restoreFailed
            report.recoveryFiles = AgentRecoveryFiles(backup: backup, preserved: nil)
        case .interveningWriter(let preserved, let backup):
            report.changeStatus = .restoreFailed
            report.recoveryFiles = AgentRecoveryFiles(backup: backup, preserved: preserved)
        default:
            report.changeStatus = .notWritten
        }
        return report
    }
}
