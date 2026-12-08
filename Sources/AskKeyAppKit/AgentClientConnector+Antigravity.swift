import Darwin
import Foundation
import AskKeyBroker
import AskKeyIntegrations

/// Antigravity (ADR 0016): the MCP entry in `~/.gemini/config/mcp_config.json`
/// and Ask Key's member `askkey-discovery` of `~/.gemini/config/hooks.json`,
/// a reminder at the start of each session. Connecting runs the adapter,
/// which checks the helper before writing, verifies its own write and undoes
/// it when verification fails, then adds the reminder.
extension AgentClientConnector {
    func antigravityAdapter() throws -> AntigravityMCPAdapter {
        AntigravityMCPAdapter(
            homeDirectory: home,
            helperURL: try resolvedHelperURL(),
            backupDirectory: supportDirectory
                .appendingPathComponent("client-backups/\(AgentClient.antigravity.proofID)", isDirectory: true),
            brokerSocketPath: BrokerConfiguration.socketURL.path,
            signing: isolatedSigning
        )
    }

    /// Whether the user file holds exactly Ask Key's entry. Every other
    /// `askkey` entry is reported and left untouched.
    static func antigravityConfigurationPresent(_ plan: AntigravityMCPPlan) throws -> Bool {
        switch plan.state {
        case .absent: return false
        case .matching: return true
        case .different: throw AntigravityMCPError.conflictingEntry
        case .disabled: throw AntigravityMCPError.disabledEntry
        }
    }

    /// The adapter's check of the entry, keeping a helper or Broker reason.
    static func antigravityConnected(_ adapter: AntigravityMCPAdapter) throws -> Bool {
        let status = try adapter.verify()
        return try verified(connected: status.connected, reason: status.reason) {
            AntigravityMCPError.verificationFailed($0)
        }
    }

    func checkAntigravity() throws -> AgentCheckReport {
        let adapter = try antigravityAdapter()
        let context = try commandDiscoveryContext(for: .antigravity)
        var reviewed: AntigravityMCPPlan?
        var report = try CommandHookOnboardingSetup.check(
            client: .antigravity,
            hook: context.hook,
            plan: localPlan(for: .antigravity),
            verifyHelper: context.verifyHelper,
            hasMCPConfiguration: {
                let plan = try adapter.plan()
                reviewed = plan
                return try Self.antigravityConfigurationPresent(plan)
            },
            isMCPConnected: { try Self.antigravityConnected(adapter) },
            // The presence check already ran `plan()`, which detects,
            // preflights and reads the entry without writing.
            previewMCP: {},
            hookTurnedOff: { antigravityReminderTurnedOff(context) }
        )
        report.plan?.antigravityMCPPlan = reviewed
        return report
    }

    func applyAntigravity(plan: AgentOnboardingPlan) throws -> AgentApplyReport {
        try Self.performExclusive(client: .antigravity) {
            do {
                let adapter = try antigravityAdapter()
                let context = try commandDiscoveryContext(for: .antigravity)
                return try CommandHookOnboardingSetup.apply(
                    client: .antigravity,
                    hook: context.hook,
                    plan: plan,
                    verifyHelper: context.verifyHelper,
                    hasMCPConfiguration: { try Self.antigravityConfigurationPresent(adapter.plan()) },
                    isMCPConnected: { try Self.antigravityConnected(adapter) },
                    applyMCP: {
                        guard let reviewed = plan.antigravityMCPPlan else {
                            throw AntigravityMCPError.configurationChanged
                        }
                        let status = try adapter.connect(reviewed)
                        guard status.connected else { throw AntigravityMCPError.verificationFailed(status.reason) }
                    },
                    applyVerifiesMCP: true,
                    hookTurnedOff: { antigravityReminderTurnedOff(context) }
                )
            } catch let error as AntigravityMCPError {
                return antigravityApplyFailure(error, plan: plan)
            }
        }
    }

    /// The helper and Broker checks run before writing; any other failed
    /// verification was undone by `connect`. A restore that failed, or
    /// another writer saving at the same time, keeps files the recovery
    /// notes point to.
    func antigravityApplyFailure(_ error: AntigravityMCPError, plan: AgentOnboardingPlan) -> AgentApplyReport {
        var report = applyFailure(error, plan: plan)
        switch error {
        case .verificationFailed(let reason):
            report.changeStatus = reason.hasPrefix("helper_") || reason.hasPrefix("broker_") ? .notWritten : .restored
        case .interveningWriter, .restoreFailed, .failedKeepingBackup, .rollbackFailed:
            report.changeStatus = .restoreFailed
            report.recoveryFiles = Self.antigravityRecoveryFiles(error)
        default:
            report.changeStatus = .notWritten
        }
        return report
    }

    static func antigravityRecoveryFiles(_ error: AntigravityMCPError) -> AgentRecoveryFiles? {
        let files: AgentRecoveryFiles
        switch error {
        case .interveningWriter(let preserved):
            files = AgentRecoveryFiles(backup: nil, preserved: preserved)
        case .failedKeepingBackup(let underlying, let backup):
            files = AgentRecoveryFiles(backup: backup, preserved: antigravityRecoveryFiles(underlying)?.preserved)
        case .rollbackFailed(_, let cleanup, let backup):
            files = AgentRecoveryFiles(backup: backup, preserved: antigravityRecoveryFiles(cleanup)?.preserved)
        default:
            return nil
        }
        return files.backup == nil && files.preserved == nil ? nil : files
    }

    /// `"enabled": false` on Ask Key's member is Antigravity's own switch for
    /// turning the reminder off. The hook file reports it like any other
    /// edit, so the member is read again only to choose the message: the
    /// reminder is turned off when it is the reviewed member apart from that
    /// flag. Reads without following a link at the file and writes nothing.
    func antigravityReminderTurnedOff(_ context: CommandDiscoverySetupContext) -> Bool {
        guard let definition = try? context.client.definition(helper: context.helper),
              let expected = try? JSONSerialization.jsonObject(with: definition) as? [String: Any],
              expected.count == 1, let own = expected.first, let reviewed = own.value as? [String: Any],
              let bytes = Self.regularFileBytes(context.client.hooksURL(home: home),
                                                limit: CommandDiscoveryHookConfiguration.maximumHooksBytes),
              let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              var member = root[own.key] as? [String: Any],
              let enabled = member.removeValue(forKey: "enabled") as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID(), !enabled.boolValue
        else { return false }
        return NSDictionary(dictionary: member).isEqual(to: reviewed)
    }

    private static func regularFileBytes(_ url: URL, limit: Int) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let bytes = try? handle.read(upToCount: limit + 1), bytes.count <= limit else { return nil }
        return bytes
    }
}
