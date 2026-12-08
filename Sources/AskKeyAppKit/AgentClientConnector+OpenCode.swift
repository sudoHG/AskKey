import Foundation
import AskKeyBroker
import AskKeyIntegrations
import AskKeySystem

/// OpenCode (ADR 0016): Ask Key's MCP entry in `~/.config/opencode/opencode.json`
/// or `opencode.jsonc`. OpenCode has no reminder before SSH (Option B), so its
/// discovery readiness is always `notOffered` and the row is Connected when
/// the MCP check passes. Connecting runs the adapter with the plan the check
/// read: it writes only over that file, checks the helper's signature before
/// writing, verifies its own write and undoes it when verification fails.
extension AgentClientConnector {
    func openCodeAdapter() throws -> OpenCodeMCPAdapter {
        OpenCodeMCPAdapter(
            homeDirectory: home,
            helperURL: try resolvedHelperURL(),
            backupDirectory: supportDirectory
                .appendingPathComponent("client-backups/\(AgentClient.opencode.proofID)", isDirectory: true),
            brokerSocketPath: BrokerConfiguration.socketURL.path,
            signing: isolatedSigning
        )
    }

    /// Whether the global file holds exactly Ask Key's entry. Every other
    /// `askkey` entry is reported and left untouched.
    static func openCodeConfigurationPresent(_ plan: OpenCodeMCPPlan) throws -> Bool {
        switch plan.state {
        case .absent: return false
        case .matching: return true
        case .different: throw OpenCodeMCPError.conflictingEntry
        case .duplicate: throw OpenCodeMCPError.duplicateEntry
        case .disabled: throw OpenCodeMCPError.disabledEntry
        }
    }

    /// The adapter's check of the entry, keeping a helper, Broker or override reason.
    static func openCodeConnected(_ adapter: OpenCodeMCPAdapter) throws -> Bool {
        let status = try adapter.verify()
        return try verified(connected: status.connected, reason: status.reason) {
            OpenCodeMCPError.verificationFailed($0)
        }
    }

    func checkOpenCode() throws -> AgentCheckReport {
        let adapter = try openCodeAdapter()
        return try Self.checkOpenCode(
            plan: localPlan(for: .opencode),
            read: { try adapter.plan() },
            isConnected: { try Self.openCodeConnected(adapter) }
        )
    }

    /// Reads the file without writing. An existing entry is only verified;
    /// otherwise the plan offers to add the entry over the file as it was read.
    static func checkOpenCode(
        plan: AgentOnboardingPlan,
        read: () throws -> OpenCodeMCPPlan,
        isConnected: () throws -> Bool
    ) throws -> AgentCheckReport {
        func report(_ outcome: AgentKnownOutcome, plan: AgentOnboardingPlan? = nil,
                    failure: AgentOnboardingFailure? = nil) -> AgentCheckReport {
            AgentCheckReport(outcome: outcome, targetSummary: AgentClient.opencode.rawValue, plan: plan,
                             failure: failure, discovery: .notOffered)
        }
        func failed(_ error: Error, _ outcome: AgentKnownOutcome) throws -> AgentCheckReport {
            if RestrictedProcessCancellation.current?() == true { throw AgentOnboardingFailure.cancelled }
            return report(outcome, failure: .from(error))
        }
        let reviewed: OpenCodeMCPPlan
        let present: Bool
        do {
            reviewed = try read()
            present = try openCodeConfigurationPresent(reviewed)
        } catch {
            return try failed(error, .notConfigured)
        }
        guard !present else {
            do {
                return try isConnected()
                    ? report(.verifiedConnected)
                    : report(.existingConfigUnverified, failure: .verificationFailed)
            } catch {
                return try failed(error, .existingConfigUnverified)
            }
        }
        var proposed = plan
        proposed.openCodeMCPPlan = reviewed
        if reviewed.createsFile {
            // A new file has no backup and no other connections to keep.
            proposed.scopeSummary = appLocalizedFormat(
                "Create %@ with Ask Key's entry.", (reviewed.file.path as NSString).abbreviatingWithTildeInPath
            )
        }
        return report(.notConfigured, plan: proposed)
    }

    func applyOpenCode(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .opencode) {
            do {
                guard let reviewed = plan.openCodeMCPPlan else { throw OpenCodeMCPError.configurationChanged }
                let status = try openCodeAdapter().connect(reviewed)
                guard status.connected else { throw OpenCodeMCPError.verificationFailed(status.reason) }
                return AgentApplyReport(outcome: .verifiedConnected, changeStatus: .verifiedAndKept, failure: nil,
                                        targetSummary: plan.targetIdentity, discovery: .notOffered)
            } catch let error as OpenCodeMCPError {
                return openCodeApplyFailure(error, plan: plan)
            }
        }
    }

    /// Only the helper's signature is checked before writing; any other
    /// failed verification was undone by `connect`. A restore that failed,
    /// or another writer saving at the same time, keeps files the recovery
    /// notes point to.
    func openCodeApplyFailure(_ error: OpenCodeMCPError, plan: AgentOnboardingPlan) -> AgentApplyReport {
        var report = applyFailure(error, plan: plan)
        report.discovery = .notOffered
        switch error {
        case .verificationFailed(let reason):
            report.changeStatus = reason == "helper_signature" ? .notWritten : .restored
        case .interveningWriter, .restoreFailed, .failedKeepingBackup, .rollbackFailed:
            report.changeStatus = .restoreFailed
            var files = Self.openCodeRecoveryFiles(error) ?? AgentRecoveryFiles()
            // Without a backup, Ask Key created the file; the notes name it instead.
            if files.backup == nil { files.configuration = plan.openCodeMCPPlan?.file }
            report.recoveryFiles = files == AgentRecoveryFiles() ? nil : files
        default:
            report.changeStatus = .notWritten
        }
        return report
    }

    static func openCodeRecoveryFiles(_ error: OpenCodeMCPError) -> AgentRecoveryFiles? {
        let files: AgentRecoveryFiles
        switch error {
        case .interveningWriter(let preserved):
            files = AgentRecoveryFiles(backup: nil, preserved: preserved)
        case .failedKeepingBackup(let underlying, let backup):
            files = AgentRecoveryFiles(backup: backup, preserved: openCodeRecoveryFiles(underlying)?.preserved)
        case .rollbackFailed(_, let cleanup, let backup):
            let kept = openCodeRecoveryFiles(cleanup)
            files = AgentRecoveryFiles(backup: backup ?? kept?.backup, preserved: kept?.preserved)
        default:
            return nil
        }
        return files.backup == nil && files.preserved == nil ? nil : files
    }
}
