import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations
import AskKeySystem
@testable import AskKeyAppKit

/// Antigravity through the connector (#402): the adapter's MCP entry, then
/// Ask Key's `SessionStart` reminder member, with a synthetic `agy` and
/// helper in an isolated home.
final class AgentOnboardingAntigravityTests: AskKeyAppTestCase {
    func testCheckApplyAndRecheckConnectMCPThenTheReminder() throws {
        let home = try AntigravityOnboardingHome()
        XCTAssertEqual(try home.connector.antigravityAdapter().configURL, home.mcp)
        let context = try home.connector.commandDiscoveryContext(for: .antigravity)
        XCTAssertEqual(context.client, .antigravity)
        XCTAssertEqual(context.hook.hooksURL, home.hooks)
        XCTAssertEqual(context.hook.backupDirectory,
                       home.support.appendingPathComponent("client-backups/antigravity-discovery", isDirectory: true))

        let checked = try home.connector.check(.antigravity)
        XCTAssertEqual(checked.outcome, .notConfigured)
        XCTAssertEqual(checked.discovery, .missing)
        XCTAssertNil(checked.failure)
        let plan = try XCTUnwrap(checked.plan)
        XCTAssertTrue(try XCTUnwrap(plan.commandHookPlan).changed)
        XCTAssertEqual(plan.antigravityMCPPlan?.state, .absent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.mcp.path))

        let applied = try home.connector.apply(.antigravity, plan: plan)
        XCTAssertEqual(applied.outcome, .verifiedConnected)
        XCTAssertEqual(applied.changeStatus, .verifiedAndKept)
        XCTAssertEqual(applied.discovery, .configured)
        XCTAssertNil(applied.failure)
        XCTAssertTrue(try String(contentsOf: home.mcp, encoding: .utf8).contains(#""askkey""#))
        XCTAssertTrue(try context.hook.hasExpectedHook())
        // Backups of a completed write are deleted.
        let backups = home.support.appendingPathComponent("client-backups/antigravity")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? [], [])

        let again = try home.connector.check(.antigravity)
        XCTAssertEqual(again.outcome, .verifiedConnected)
        XCTAssertEqual(again.discovery, .configured)
        XCTAssertNil(again.plan)
        XCTAssertTrue(try home.connector.preview(.antigravity).connected)
        XCTAssertTrue(try home.connector.connect(.antigravity))
    }

    func testAConfiguredEntryKeepsTheHelperAndBrokerReason() throws {
        let home = try AntigravityOnboardingHome()
        _ = try home.connector.apply(.antigravity, plan: XCTUnwrap(home.connector.check(.antigravity).plan))
        let mcp = try Data(contentsOf: home.mcp)
        let hooks = try Data(contentsOf: home.hooks)

        try home.fault("broker-down", true)
        let unhealthy = try home.connector.check(.antigravity)
        XCTAssertEqual(unhealthy.failure, .brokerUnavailable)
        XCTAssertEqual(unhealthy.outcome, .existingConfigUnverified)
        XCTAssertNil(unhealthy.plan)
        XCTAssertEqual(
            AgentOnboardingCopy.message(for: .antigravity, failure: try XCTUnwrap(unhealthy.failure), change: .notWritten),
            AgentOnboardingCopy.message(for: .antigravity, failure: .brokerUnavailable, change: .notWritten)
        )
        try home.fault("broker-down", false)
        try home.fault("helper-broken", true)
        XCTAssertEqual(try home.connector.check(.antigravity).failure, .helperMismatch)
        try home.fault("helper-broken", false)
        XCTAssertEqual(try Data(contentsOf: home.mcp), mcp)
        XCTAssertEqual(try Data(contentsOf: home.hooks), hooks)

        // Repairing only the reminder checks the existing entry first.
        try FileManager.default.removeItem(at: home.hooks)
        let repair = try XCTUnwrap(home.connector.check(.antigravity).plan)
        XCTAssertTrue(repair.configurationPresent)
        try home.fault("broker-down", true)
        let applied = try home.connector.apply(.antigravity, plan: repair)
        XCTAssertEqual(applied.failure, .brokerUnavailable)
        XCTAssertEqual(applied.changeStatus, .notWritten)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.hooks.path))
        XCTAssertEqual(try Data(contentsOf: home.mcp), mcp)
    }

    func testAnMCPFileChangedAfterReviewIsNotWritten() throws {
        let home = try AntigravityOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.antigravity).plan)
        let edited = Data(#"{"mcpServers": {"synthetic": {"command": "/usr/bin/true"}}}"#.utf8)
        try home.writeMCP(edited)

        let applied = try home.connector.apply(.antigravity, plan: plan)
        XCTAssertEqual(applied.failure, .planChanged)
        XCTAssertEqual(applied.changeStatus, .notWritten)
        XCTAssertEqual(try Data(contentsOf: home.mcp), edited)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.hooks.path))
    }

    func testAnEntryTurnedOffInAntigravityIsReportedAndLeftAlone() throws {
        let home = try AntigravityOnboardingHome()
        let disabled = Data(#"{"mcpServers": {"askkey": {"command": "\#(home.helper.path)", "args": ["mcp"], "disabled": true}}}"#.utf8)
        try home.writeMCP(disabled)
        let report = try home.connector.check(.antigravity)
        XCTAssertEqual(report.failure, .entryDisabled)
        XCTAssertNil(report.plan)
        XCTAssertEqual(try Data(contentsOf: home.mcp), disabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.hooks.path))
    }

    func testTheReminderTurnedOffInAntigravityIsNotANameConflict() throws {
        let home = try AntigravityOnboardingHome()
        _ = try home.connector.apply(.antigravity, plan: XCTUnwrap(home.connector.check(.antigravity).plan))

        let off = try home.editMember { $0["enabled"] = false }
        let report = try home.connector.check(.antigravity)
        XCTAssertEqual(report.failure, .hooksDisabled)
        XCTAssertEqual(report.discovery, .disabled)
        XCTAssertNil(report.plan)
        XCTAssertEqual(try Data(contentsOf: home.hooks), off)
        let context = try home.connector.commandDiscoveryContext(for: .antigravity)
        XCTAssertTrue(home.connector.antigravityReminderTurnedOff(context))

        // Anything else is an edit: the flag as a number, or the flag with another change.
        let edits: [(String, ([String: Any]) -> [String: Any])] = [
            ("enabled 0", { var member = $0; member["enabled"] = 0; return member }),
            ("off and slower", { var member = $0; member["enabled"] = false; member["timeout"] = 30; return member }),
            ("extra event", { var member = $0; member["PreToolUse"] = [] as [Any]; return member }),
        ]
        for (name, edit) in edits {
            try home.restoreMember()
            let bytes = try home.editMember { $0 = edit($0) }
            let edited = try home.connector.check(.antigravity)
            XCTAssertEqual(edited.failure, .customDiscoveryHook, name)
            XCTAssertEqual(edited.discovery, .unavailable, name)
            XCTAssertEqual(try Data(contentsOf: home.hooks), bytes, name)
        }
    }

    func testWriterRecoveryErrorsKeepTheirFilesForTheRecoveryNotes() throws {
        let home = try AntigravityOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.antigravity).plan)
        let backup = URL(fileURLWithPath: "/tmp/askkey-synthetic/antigravity-mcp-synthetic.bak")
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.askkey-antigravity-mcp-synthetic")
        let cases: [(AntigravityMCPError, AgentRecoveryFiles?)] = [
            (.rollbackFailed(original: .verificationFailed("client_mismatch"),
                             cleanup: .interveningWriter(preserved: preserved), backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: preserved)),
            (.rollbackFailed(original: .verificationFailed("client_mismatch"), cleanup: .restoreFailed, backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: nil)),
            (.rollbackFailed(original: .verificationFailed("client_mismatch"), cleanup: .restoreFailed, backup: nil), nil),
            (.failedKeepingBackup(.interveningWriter(preserved: preserved), backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: preserved)),
            (.failedKeepingBackup(.writeFailed, backup: backup), AgentRecoveryFiles(backup: backup, preserved: nil)),
            (.interveningWriter(preserved: preserved), AgentRecoveryFiles(backup: nil, preserved: preserved)),
            (.restoreFailed, nil),
        ]
        for (error, files) in cases {
            let report = home.connector.antigravityApplyFailure(error, plan: plan)
            XCTAssertEqual(report.failure, .restoreFailed, "\(error)")
            XCTAssertEqual(report.changeStatus, .restoreFailed, "\(error)")
            XCTAssertEqual(report.recoveryFiles, files, "\(error)")
        }

        let undone = home.connector.antigravityApplyFailure(.verificationFailed("client_mismatch"), plan: plan)
        XCTAssertEqual(undone.failure, .verificationFailed)
        XCTAssertEqual(undone.changeStatus, .restored)
        XCTAssertNil(undone.recoveryFiles)
        // The helper and Broker checks run before anything is written.
        let beforeWrite = home.connector.antigravityApplyFailure(.verificationFailed("broker_unhealthy"), plan: plan)
        XCTAssertEqual(beforeWrite.failure, .brokerUnavailable)
        XCTAssertEqual(beforeWrite.changeStatus, .notWritten)
        let changed = home.connector.antigravityApplyFailure(.configurationChanged, plan: plan)
        XCTAssertEqual(changed.failure, .planChanged)
        XCTAssertEqual(changed.changeStatus, .notWritten)
    }

    /// A reminder change the hook writer could not undo keeps its files for
    /// the recovery notes. Without a backup, the notes name `hooks.json`
    /// instead of claiming one.
    func testHookRestoreFailuresKeepTheirFilesForTheRecoveryNotes() throws {
        let previousLanguage = AppLanguage.current
        AppLanguage.current = "en"
        defer { AppLanguage.current = previousLanguage }
        let hooks = URL(fileURLWithPath: "/tmp/askkey-synthetic/.gemini/config/hooks.json")
        let backup = URL(fileURLWithPath: "/tmp/askkey-synthetic/antigravity-hooks-synthetic.bak")
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-hooks-synthetic")
        let cases: [(CommandDiscoveryHookConfigurationError, AgentRecoveryFiles?)] = [
            (.rollbackIncomplete(file: hooks, backup: backup, preserved: nil), AgentRecoveryFiles(backup: backup)),
            (.rollbackIncomplete(file: hooks, backup: backup, preserved: preserved),
             AgentRecoveryFiles(backup: backup, preserved: preserved)),
            (.rollbackIncomplete(file: hooks, backup: nil, preserved: preserved),
             AgentRecoveryFiles(preserved: preserved, configuration: hooks)),
            (.rollbackIncomplete(file: hooks, backup: nil, preserved: nil), AgentRecoveryFiles(configuration: hooks)),
            (.rollbackFailed, nil),
        ]
        for (error, files) in cases {
            XCTAssertEqual(AgentOnboardingFailure.from(error), .restoreFailed, "\(error)")
            let report = try XCTUnwrap(CommandHookOnboardingSetup.restoreFailedReport(client: .antigravity, error: error))
            XCTAssertEqual(report.outcome, .configuredUnverified, "\(error)")
            XCTAssertEqual(report.changeStatus, .restoreFailed, "\(error)")
            XCTAssertEqual(report.failure, .restoreFailed, "\(error)")
            XCTAssertEqual(report.recoveryFiles, files, "\(error)")
        }
        XCTAssertNil(CommandHookOnboardingSetup.restoreFailedReport(
            client: .antigravity, error: CommandDiscoveryHookConfigurationError.writeFailed))

        let plain = AgentOnboardingCopy.recoveryNotes(for: .antigravity)
        XCTAssertEqual(
            AgentOnboardingCopy.recoveryNotes(for: .antigravity, files: AgentRecoveryFiles(backup: backup, preserved: preserved)),
            plain + " The original settings are in /tmp/askkey-synthetic/antigravity-hooks-synthetic.bak."
                + " A copy saved by another program is in /tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-hooks-synthetic."
        )
        let unbacked = AgentOnboardingCopy.recoveryNotes(
            for: .antigravity, files: AgentRecoveryFiles(preserved: preserved, configuration: hooks)
        )
        XCTAssertTrue(unbacked.contains("could not undo its change to /tmp/askkey-synthetic/.gemini/config/hooks.json"),
                      unbacked)
        XCTAssertTrue(unbacked.hasSuffix(
            " A copy saved by another program is in /tmp/askkey-synthetic/.gemini/config/.askkey-antigravity-hooks-synthetic."
        ), unbacked)
        XCTAssertFalse(unbacked.contains("backup"), unbacked)
        XCTAssertFalse(unbacked.contains("original settings"), unbacked)
        XCTAssertEqual(
            AgentOnboardingCopy.restoreFailedDetail(for: .antigravity, files: AgentRecoveryFiles(configuration: hooks),
                                                    change: .restoreFailed),
            "The connection did not finish, and Ask Key could not undo its change to /tmp/askkey-synthetic/.gemini/config/hooks.json. Writing has stopped."
        )
    }

    @MainActor
    func testTheCoordinatorKeepsRecoveryFilesAndDropsTheReviewedPlan() async throws {
        let files = AgentRecoveryFiles(
            backup: URL(fileURLWithPath: "/tmp/askkey-synthetic/antigravity-mcp-synthetic.bak"),
            preserved: URL(fileURLWithPath: "/tmp/askkey-synthetic/.askkey-antigravity-mcp-synthetic")
        )
        let plan = AgentOnboardingPlan(
            client: .antigravity, createdAt: .distantPast, targetIdentity: "Antigravity", scopeSummary: "",
            configurationPresent: false, verifiesOnly: false, preconditionSummary: ""
        )
        let coordinator = AgentOnboardingCoordinator(operations: .init(
            check: { _, _ in
                AgentCheckReport(outcome: .notConfigured, targetSummary: "Antigravity", plan: plan, failure: nil,
                                 discovery: .missing)
            },
            apply: { _, _, _ in
                AgentApplyReport(outcome: .notConfigured, changeStatus: .restoreFailed, failure: .restoreFailed,
                                 targetSummary: "Antigravity", discovery: .unavailable, recoveryFiles: files)
            },
            authenticate: { .confirmed }
        ))
        await coordinator.startCheck(.antigravity)
        await coordinator.confirm(.antigravity)
        let session = coordinator.session(for: .antigravity)
        XCTAssertEqual(session.attempt.phase, .recoveryRequired)
        XCTAssertEqual(session.attempt.recoveryFiles, files)
        XCTAssertNil(session.plan)
        XCTAssertTrue(AgentAccessPresentation(client: .antigravity, session: session).offersRecoveryNotes)
    }

    func testAntigravityAdapterErrorsMapToOnboardingFailures() {
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/preserved")
        let cases: [(AntigravityMCPError, AgentOnboardingFailure)] = [
            (.notInstalled, .cliMissing),
            (.unsupportedVersion, .unsupportedVersion),
            (.unsupportedCLI, .unsupportedVersion),
            (.unsafeConfiguration, .unsafeConfig),
            (.writeFailed, .unsafeConfig),
            (.invalidConfiguration, .illegalConfig),
            (.conflictingEntry, .nameConflict),
            (.disabledEntry, .entryDisabled),
            (.configurationChanged, .planChanged),
            (.interveningWriter(preserved: preserved), .restoreFailed),
            (.restoreFailed, .restoreFailed),
            (.failedKeepingBackup(.writeFailed, backup: preserved), .restoreFailed),
            (.rollbackFailed(original: .timeout, cleanup: .restoreFailed, backup: nil), .restoreFailed),
            (.cancelled, .cancelled),
            (.timeout, .timedOut),
            (.outputTooLarge, .communicationFailed),
            (.processFailed, .communicationFailed),
            (.verificationFailed("helper_signature"), .helperMismatch),
            (.verificationFailed("helper_contract"), .helperMismatch),
            (.verificationFailed("broker_unhealthy"), .brokerUnavailable),
            (.verificationFailed("configuration_disabled"), .entryDisabled),
            (.verificationFailed("configuration_conflict"), .nameConflict),
            (.verificationFailed("client_mismatch"), .verificationFailed),
            (.verificationFailed("readback"), .verificationFailed),
        ]
        for (error, failure) in cases {
            XCTAssertEqual(AgentOnboardingFailure.from(error), failure, "\(error)")
        }
    }
}

/// An isolated home with a synthetic `agy` and Ask Key helper. `agy mcp list`
/// lists the `askkey` entry it reads from the user file.
private final class AntigravityOnboardingHome {
    let root: URL
    let home: URL
    let support: URL
    let helper: URL

    var mcp: URL { home.appendingPathComponent(".gemini/config/mcp_config.json") }
    var hooks: URL { home.appendingPathComponent(".gemini/config/hooks.json") }

    var connector: AgentClientConnector {
        AgentClientConnector(home: home, supportDirectory: support, helperURL: helper)
    }

    init() throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("ak-antigravity-ui-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        support = root.appendingPathComponent("support")
        helper = root.appendingPathComponent("askkey")
        let cli = home.appendingPathComponent(".local/bin/agy")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        try install(cli, script: """
        #!/bin/sh
        [ "$HOME" = '\(home.path)' ] || exit 90
        config="$HOME/.gemini/config/mcp_config.json"
        case "$*" in
          --version) printf '1.5.25\\n'; exit 0;;
          "mcp list --help") printf 'Usage: agy mcp list [flags]\\n'; exit 0;;
          "mcp list")
            command=$(/usr/bin/plutil -extract mcpServers.askkey.command raw -o - "$config" 2>/dev/null) || {
              printf 'No MCP servers configured.\\n'; exit 0; }
            status=enabled
            [ "$(/usr/bin/plutil -extract mcpServers.askkey.disabled raw -o - "$config" 2>/dev/null)" = true ] && status=disabled
            printf '%-8s%-7s%-10s%s\\n' NAME TYPE STATUS COMMAND/URL
            printf '%-8s%-7s%-10s%s\\n' askkey stdio "$status" "$command mcp"
            exit 0;;
        esac
        exit 64
        """)
        let health = try JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        try install(helper, script: """
        #!/bin/sh
        case "$1" in
          hook) printf '%s\\n' '{"protocolVersion":1,"clients":["antigravity"]}';;
          mcp)
            cat > /dev/null
            [ -f '\(root.path)/helper-broken' ] && { printf '{}\\n'; exit 0; }
            printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","serverInfo":{"name":"askkey","version":"\(AskKeyVersion.current)"}}}'
            printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"list_credentials"},{"name":"run"}]}}';;
          health)
            [ -f '\(root.path)/broker-down' ] && exit 1
            printf '%s\\n' '\(String(decoding: health, as: UTF8.self))';;
          *) exit 64;;
        esac
        """)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Turns a synthetic helper fault on or off: `broker-down` or `helper-broken`.
    func fault(_ name: String, _ on: Bool) throws {
        let marker = root.appendingPathComponent(name)
        if on { try Data().write(to: marker) } else { try? FileManager.default.removeItem(at: marker) }
    }

    func writeMCP(_ bytes: Data) throws {
        try FileManager.default.createDirectory(at: mcp.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try bytes.write(to: mcp)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: mcp.path)
    }

    /// Rewrites Ask Key's member of the hooks file and returns the new bytes.
    @discardableResult
    func editMember(_ edit: (inout [String: Any]) -> Void) throws -> Data {
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: hooks)) as? [String: Any])
        var member = try XCTUnwrap(document["askkey-discovery"] as? [String: Any])
        edit(&member)
        document["askkey-discovery"] = member
        let bytes = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try bytes.write(to: hooks)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hooks.path)
        return bytes
    }

    /// Puts Ask Key's reviewed member back.
    func restoreMember() throws {
        let definition = try CommandDiscoveryClient.antigravity.definition(helper: helper)
        let reviewed = try XCTUnwrap(JSONSerialization.jsonObject(with: definition) as? [String: Any])
        let member = try XCTUnwrap(reviewed["askkey-discovery"] as? [String: Any])
        try editMember { $0 = member }
    }

    private func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
