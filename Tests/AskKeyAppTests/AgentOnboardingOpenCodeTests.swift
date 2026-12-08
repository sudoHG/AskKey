import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations
import AskKeySystem
@testable import AskKeyAppKit

/// OpenCode through the connector (#404): the adapter's MCP entry and no
/// reminder before SSH, with a synthetic `opencode` and helper in an
/// isolated home.
final class AgentOnboardingOpenCodeTests: AskKeyAppTestCase {
    func testCheckApplyAndRecheckConnectTheMCPEntryWithoutAReminder() throws {
        let home = try OpenCodeOnboardingHome()
        XCTAssertEqual(try home.connector.openCodeAdapter().files.jsonURL, home.json)
        XCTAssertNil(AgentClient.opencode.discoveryClient)

        let checked = try home.connector.check(.opencode)
        XCTAssertEqual(checked.outcome, .notConfigured)
        XCTAssertEqual(checked.discovery, .notOffered)
        XCTAssertNil(checked.failure)
        let plan = try XCTUnwrap(checked.plan)
        XCTAssertNil(plan.commandHookPlan)
        XCTAssertFalse(plan.configurationPresent)
        XCTAssertEqual(plan.openCodeMCPPlan?.state, .absent)
        XCTAssertEqual(plan.openCodeMCPPlan?.file, home.json)
        // A file Ask Key creates has no backup, and the confirmation says so.
        XCTAssertEqual(plan.scopeSummary, appLocalizedFormat("Create %@ with Ask Key's entry.",
                                                             (home.json.path as NSString).abbreviatingWithTildeInPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.json.path))

        let applied = try home.connector.apply(.opencode, plan: plan)
        XCTAssertEqual(applied.outcome, .verifiedConnected)
        XCTAssertEqual(applied.changeStatus, .verifiedAndKept)
        XCTAssertEqual(applied.discovery, .notOffered)
        XCTAssertNil(applied.failure)
        XCTAssertTrue(try String(contentsOf: home.json, encoding: .utf8).contains(#""askkey""#))
        // Backups of a completed write are deleted.
        XCTAssertEqual(home.backups, [])

        let again = try home.connector.check(.opencode)
        XCTAssertEqual(again.outcome, .verifiedConnected)
        XCTAssertEqual(again.discovery, .notOffered)
        XCTAssertNil(again.plan)
        let preview = try home.connector.preview(.opencode)
        XCTAssertTrue(preview.connected)
        XCTAssertEqual(preview.discovery, .notOffered)
        XCTAssertTrue(try home.connector.connect(.opencode))
    }

    func testAConfiguredEntryKeepsTheHelperBrokerAndOverrideReason() throws {
        let home = try OpenCodeOnboardingHome()
        _ = try home.connector.apply(.opencode, plan: XCTUnwrap(home.connector.check(.opencode).plan))
        let bytes = try Data(contentsOf: home.json)

        let cases: [(String, AgentOnboardingFailure)] = [
            ("broker-down", .brokerUnavailable),
            ("helper-broken", .helperMismatch),
            ("override", .entryOverridden),
            ("unreadable", .communicationFailed),
            ("missing", .verificationFailed),
        ]
        for (fault, failure) in cases {
            try home.fault(fault, true)
            let report = try home.connector.check(.opencode)
            XCTAssertEqual(report.failure, failure, fault)
            XCTAssertEqual(report.outcome, .existingConfigUnverified, fault)
            XCTAssertEqual(report.discovery, .notOffered, fault)
            XCTAssertNil(report.plan, fault)
            try home.fault(fault, false)
        }
        XCTAssertEqual(try Data(contentsOf: home.json), bytes)
        XCTAssertEqual(try home.connector.check(.opencode).outcome, .verifiedConnected)
    }

    func testAnExistingSchemaLessFileKeepsTheSharedConfirmationAndIsNeverLoaded() throws {
        let home = try OpenCodeOnboardingHome()
        try home.write(#"{"theme": "synthetic"}"#)
        let plan = try XCTUnwrap(home.connector.check(.opencode).plan)
        XCTAssertEqual(plan.scopeSummary, home.connector.localPlan(for: .opencode).scopeSummary)
        XCTAssertEqual(try home.connector.apply(.opencode, plan: plan).outcome, .verifiedConnected)

        // OpenCode would stamp `$schema` into the file, so the check reads it
        // back and probes the helper without loading OpenCode.
        let bytes = try Data(contentsOf: home.json)
        let checked = try home.connector.check(.opencode)
        XCTAssertEqual(checked.outcome, .verifiedConnected)
        XCTAssertEqual(checked.discovery, .notOffered)
        XCTAssertEqual(try Data(contentsOf: home.json), bytes)
        XCTAssertFalse(home.calls.contains("debug config --pure"))
    }

    func testBothConfigurationFilesStopTheCheck() throws {
        let home = try OpenCodeOnboardingHome()
        let jsonc = home.json.deletingLastPathComponent().appendingPathComponent("opencode.jsonc")
        try home.write(#"{"theme": "synthetic"}"#)
        try Data(#"{"mcp": {}}"#.utf8).write(to: jsonc)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jsonc.path)
        try home.write(#"{"mcp": {}}"#)

        let report = try home.connector.check(.opencode)
        XCTAssertEqual(report.failure, .ambiguousConfiguration)
        XCTAssertEqual(report.outcome, .notConfigured)
        XCTAssertNil(report.plan)
        XCTAssertEqual(try String(contentsOf: home.json, encoding: .utf8), #"{"mcp": {}}"#)
        XCTAssertEqual(try String(contentsOf: jsonc, encoding: .utf8), #"{"mcp": {}}"#)
        XCTAssertEqual(
            AgentOnboardingCopy.message(for: .opencode, failure: .ambiguousConfiguration, change: .notWritten),
            appLocalized("OpenCode has both opencode.json and opencode.jsonc; put an mcp section in only one of them, then check again.")
        )
    }

    func testAFileChangedAfterReviewIsNotWritten() throws {
        let home = try OpenCodeOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.opencode).plan)
        let edited = #"{"mcp": {"servers": {"synthetic": {"type": "local", "command": ["/usr/bin/true"]}}}}"#
        try home.write(edited)

        let applied = try home.connector.apply(.opencode, plan: plan)
        XCTAssertEqual(applied.failure, .planChanged)
        XCTAssertEqual(applied.changeStatus, .notWritten)
        XCTAssertEqual(try String(contentsOf: home.json, encoding: .utf8), edited)
    }

    func testAnUntrustedHelperStopsBeforeWriting() throws {
        let home = try OpenCodeOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.opencode).plan)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: home.helper.path)

        let applied = try home.connector.apply(.opencode, plan: plan)
        XCTAssertEqual(applied.failure, .helperMismatch)
        XCTAssertEqual(applied.changeStatus, .notWritten)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.json.path))
    }

    func testAnOverrideFoundAfterTheWriteIsUndone() throws {
        let home = try OpenCodeOnboardingHome()
        try home.fault("override", true)
        let plan = try XCTUnwrap(home.connector.check(.opencode).plan)

        let applied = try home.connector.apply(.opencode, plan: plan)
        XCTAssertEqual(applied.failure, .entryOverridden)
        XCTAssertEqual(applied.changeStatus, .restored)
        XCTAssertEqual(applied.discovery, .notOffered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.json.path))
        XCTAssertEqual(home.backups, [])
    }

    func testEntriesThatAreNotAskKeysAreReportedAndLeftAlone() throws {
        let home = try OpenCodeOnboardingHome()
        let helper = home.helper.path
        let cases: [(String, AgentOnboardingFailure)] = [
            (#"{"mcp": {"servers": {"askkey": {"type": "local", "command": ["\#(helper)", "mcp"], "enabled": false}}}}"#,
             .entryDisabled),
            (#"{"mcp": {"askkey": {"type": "local", "command": ["\#(helper)", "mcp"], "disabled": true}}}"#,
             .entryDisabled),
            (#"{"mcp": {"servers": {"askkey": {"type": "local", "command": ["/usr/bin/true"]}}}}"#, .nameConflict),
            (#"{"mcp": {"askkey": {"type": "local", "command": ["\#(helper)", "mcp"]}, "servers": {"askkey": {"type": "local", "command": ["\#(helper)", "mcp"]}}}}"#,
             .nameConflict),
        ]
        for (text, failure) in cases {
            try home.write(text)
            let report = try home.connector.check(.opencode)
            XCTAssertEqual(report.failure, failure, text)
            XCTAssertEqual(report.outcome, .notConfigured, text)
            XCTAssertEqual(report.discovery, .notOffered, text)
            XCTAssertNil(report.plan, text)
            XCTAssertEqual(try String(contentsOf: home.json, encoding: .utf8), text)
        }
    }

    func testAMissingClientIsNotFound() throws {
        let plan = try OpenCodeOnboardingHome().connector.localPlan(for: .opencode)
        let report = try AgentClientConnector.checkOpenCode(
            plan: plan, read: { throw OpenCodeMCPError.notInstalled },
            isConnected: { XCTFail("Nothing to verify"); return false }
        )
        XCTAssertEqual(report.failure, .cliMissing)
        XCTAssertEqual(report.outcome, .notConfigured)
        XCTAssertEqual(report.discovery, .notOffered)
        XCTAssertNil(report.plan)
    }

    func testWriterRecoveryErrorsKeepTheirFilesForTheRecoveryNotes() throws {
        let home = try OpenCodeOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.opencode).plan)
        let backup = URL(fileURLWithPath: "/tmp/askkey-synthetic/opencode-json-synthetic.bak")
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/.askkey-opencode-json-synthetic")
        let cases: [(OpenCodeMCPError, AgentRecoveryFiles?)] = [
            (.rollbackFailed(original: .verificationFailed("client_mismatch"),
                             cleanup: .interveningWriter(preserved: preserved), backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: preserved)),
            (.rollbackFailed(original: .verificationFailed("client_mismatch"), cleanup: .restoreFailed, backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: nil)),
            (.rollbackFailed(original: .verificationFailed("client_mismatch"),
                             cleanup: .failedKeepingBackup(.writeFailed, backup: backup), backup: nil),
             AgentRecoveryFiles(backup: backup, preserved: nil)),
            // Without a backup Ask Key created the file, and the notes name it.
            (.rollbackFailed(original: .verificationFailed("client_mismatch"), cleanup: .restoreFailed, backup: nil),
             AgentRecoveryFiles(configuration: home.json)),
            (.failedKeepingBackup(.interveningWriter(preserved: preserved), backup: backup),
             AgentRecoveryFiles(backup: backup, preserved: preserved)),
            (.failedKeepingBackup(.writeFailed, backup: backup), AgentRecoveryFiles(backup: backup, preserved: nil)),
            (.interveningWriter(preserved: preserved),
             AgentRecoveryFiles(backup: nil, preserved: preserved, configuration: home.json)),
            (.restoreFailed, AgentRecoveryFiles(configuration: home.json)),
        ]
        for (error, files) in cases {
            let report = home.connector.openCodeApplyFailure(error, plan: plan)
            XCTAssertEqual(report.failure, .restoreFailed, "\(error)")
            XCTAssertEqual(report.changeStatus, .restoreFailed, "\(error)")
            XCTAssertEqual(report.recoveryFiles, files, "\(error)")
            XCTAssertEqual(report.discovery, .notOffered, "\(error)")
        }

        // Only the helper's signature is checked before writing; every other
        // failed verification was undone.
        let beforeWrite = home.connector.openCodeApplyFailure(.verificationFailed("helper_signature"), plan: plan)
        XCTAssertEqual(beforeWrite.failure, .helperMismatch)
        XCTAssertEqual(beforeWrite.changeStatus, .notWritten)
        for (reason, failure) in [("broker_unhealthy", AgentOnboardingFailure.brokerUnavailable),
                                  ("client_override", .entryOverridden), ("client_mismatch", .verificationFailed)] {
            let undone = home.connector.openCodeApplyFailure(.verificationFailed(reason), plan: plan)
            XCTAssertEqual(undone.failure, failure, reason)
            XCTAssertEqual(undone.changeStatus, .restored, reason)
            XCTAssertNil(undone.recoveryFiles, reason)
        }
        let changed = home.connector.openCodeApplyFailure(.configurationChanged, plan: plan)
        XCTAssertEqual(changed.failure, .planChanged)
        XCTAssertEqual(changed.changeStatus, .notWritten)
    }

    @MainActor
    func testTheCoordinatorKeepsRecoveryFilesAndDropsTheReviewedPlan() async throws {
        let files = AgentRecoveryFiles(
            backup: URL(fileURLWithPath: "/tmp/askkey-synthetic/opencode-json-synthetic.bak"),
            preserved: URL(fileURLWithPath: "/tmp/askkey-synthetic/.askkey-opencode-json-synthetic")
        )
        let plan = AgentOnboardingPlan(
            client: .opencode, createdAt: .distantPast, targetIdentity: "OpenCode", scopeSummary: "",
            configurationPresent: false, verifiesOnly: false, preconditionSummary: ""
        )
        let results: [(AgentApplyReport, AgentOnboardingPhase)] = [
            (AgentApplyReport(outcome: .notConfigured, changeStatus: .restoreFailed, failure: .restoreFailed,
                              targetSummary: "OpenCode", discovery: .notOffered, recoveryFiles: files), .recoveryRequired),
            (AgentApplyReport(outcome: .notConfigured, changeStatus: .notWritten, failure: .helperMismatch,
                              targetSummary: "OpenCode", discovery: .notOffered), .needsAction),
        ]
        for (result, phase) in results {
            let coordinator = AgentOnboardingCoordinator(operations: .init(
                check: { _, _ in
                    AgentCheckReport(outcome: .notConfigured, targetSummary: "OpenCode", plan: plan, failure: nil,
                                     discovery: .notOffered)
                },
                apply: { _, _, _ in result },
                authenticate: { .confirmed }
            ))
            await coordinator.startCheck(.opencode)
            await coordinator.confirm(.opencode)
            let session = coordinator.session(for: .opencode)
            XCTAssertEqual(session.attempt.phase, phase)
            XCTAssertEqual(session.attempt.recoveryFiles, result.recoveryFiles)
            XCTAssertNil(session.plan)
            XCTAssertEqual(AgentAccessPresentation(client: .opencode, session: session).offersRecoveryNotes,
                           phase == .recoveryRequired)
        }
    }

    func testOpenCodeAdapterErrorsMapToOnboardingFailures() {
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/preserved")
        let cases: [(OpenCodeMCPError, AgentOnboardingFailure)] = [
            (.notInstalled, .cliMissing),
            (.unsupportedVersion, .unsupportedVersion),
            (.unsafeConfiguration, .unsafeConfig),
            (.writeFailed, .unsafeConfig),
            (.invalidConfiguration, .illegalConfig),
            (.ambiguousConfiguration, .ambiguousConfiguration),
            (.conflictingEntry, .nameConflict),
            (.duplicateEntry, .nameConflict),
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
            (.verificationFailed("client_override"), .entryOverridden),
            (.verificationFailed("client_unreadable"), .communicationFailed),
            (.verificationFailed("client_mismatch"), .verificationFailed),
            (.verificationFailed("not_configured"), .verificationFailed),
            (.verificationFailed("readback"), .verificationFailed),
        ]
        for (error, failure) in cases {
            XCTAssertEqual(AgentOnboardingFailure.from(error), failure, "\(error)")
        }
    }
}

/// An isolated home with a synthetic `opencode` and Ask Key helper.
/// `debug config --pure` stamps `$schema` into schema-less global files, as
/// OpenCode does, and resolves the `askkey` entry it reads from the user
/// file, unless a fault marker says otherwise.
private final class OpenCodeOnboardingHome {
    let root: URL
    let home: URL
    let support: URL
    let helper: URL

    var json: URL { home.appendingPathComponent(".config/opencode/opencode.json") }

    var connector: AgentClientConnector {
        AgentClientConnector(home: home, supportDirectory: support, helperURL: helper)
    }

    /// The synthetic `opencode`'s arguments, one call per line.
    var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// Files left in the OpenCode backup directory.
    var backups: [String] {
        (try? FileManager.default.contentsOfDirectory(
            atPath: support.appendingPathComponent("client-backups/opencode").path
        )) ?? []
    }

    init() throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("ak-opencode-ui-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        support = root.appendingPathComponent("support")
        helper = root.appendingPathComponent("askkey")
        let cli = home.appendingPathComponent(".opencode/bin/opencode")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        try install(cli, script: """
        #!/bin/sh
        H='\(home.path)'
        R='\(root.path)'
        cfg="$H/.config/opencode"
        printf '%s\\n' "$*" >> "$R/calls"
        [ "$*" = --version ] && { printf '1.19.6\\n'; exit 0; }
        [ "$HOME" = "$H" ] || exit 90
        [ "$*" = "debug config --pure" ] || exit 64
        # Like OpenCode, stamp `$schema` into every loaded global file that lacks it.
        for f in "$cfg/opencode.jsonc" "$cfg/opencode.json" "$cfg/config.json"; do
          [ -f "$f" ] || continue
          /usr/bin/grep -q '"\\$schema"' "$f" && continue
          { printf '{\\n  "$schema": "https://opencode.ai/config.json",'; /usr/bin/tail -c +2 "$f"; } > "$R/stamped"
          /bin/cat "$R/stamped" > "$f"
        done
        [ -f "$R/unreadable" ] && exit 1
        [ -f "$R/missing" ] && { printf '{"username":"synthetic"}\\n'; exit 0; }
        if [ -f "$R/override" ]; then
          printf '%s\\n' '{"mcp":{"askkey":{"type":"remote","url":"https://example.invalid/mcp","enabled":true}}}'
          exit 0
        fi
        entry=''
        for f in "$cfg/opencode.jsonc" "$cfg/opencode.json"; do
          [ -f "$f" ] || continue
          for key in mcp.askkey mcp.servers.askkey; do
            found=$(/usr/bin/plutil -extract "$key" json -o - "$f" 2>/dev/null) && { entry=$found; break 2; }
          done
        done
        members=''
        [ -n "$entry" ] && members="\\"mcp\\":{\\"askkey\\":$entry},"
        printf '{%s"username":"synthetic"}\\n' "$members"
        """)
        let health = try JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        try install(helper, script: """
        #!/bin/sh
        case "$1" in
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

    /// Turns a synthetic fault on or off: `broker-down`, `helper-broken`, or
    /// what `debug config` resolves: `override`, `unreadable` or `missing`.
    func fault(_ name: String, _ on: Bool) throws {
        let marker = root.appendingPathComponent(name)
        if on { try Data().write(to: marker) } else { try? FileManager.default.removeItem(at: marker) }
    }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(text.utf8).write(to: json)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: json.path)
    }

    private func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
