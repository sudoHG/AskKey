import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations
import AskKeySystem
@testable import AskKeyAppKit

/// GitHub Copilot through the connector (#399): the adapter's MCP entry,
/// then the owned discovery hook, with a synthetic `copilot` and helper in
/// an isolated home.
final class AgentOnboardingCopilotTests: AskKeyAppTestCase {
    func testConnectConfirmsBackupThenANewCoordinatorFindsTheConnection() async throws {
        let home = try CopilotOnboardingHome()
        try FileManager.default.createDirectory(at: home.mcp.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{}}"#.utf8).write(to: home.mcp)
        let operations = AgentOnboardingRuntime.liveOperations(connector: home.connector, authenticate: { .confirmed })
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .copilot), .notConnected)
        await coordinator.activate(.copilot)
        let pending = coordinator.session(for: .copilot)
        XCTAssertEqual(pending.attempt.phase, .readyToConfirm)
        XCTAssertEqual(AgentAccessPresentation(client: .copilot, session: pending).headline, appLocalizedFormat(
            "Ask Key will add itself to %@'s settings and back up the current ones.", "GitHub Copilot"))
        await coordinator.confirm(.copilot)
        XCTAssertEqual(coordinator.expandedClient, .copilot)
        XCTAssertEqual(coordinator.group(for: .copilot), .connected)
        XCTAssertEqual(coordinator.session(for: .copilot).attempt.phase, .completed)
        let relaunched = AgentOnboardingCoordinator(operations: operations)
        await relaunched.refreshSettings()?.value
        XCTAssertEqual(relaunched.group(for: .copilot), .connected)
        XCTAssertNil(relaunched.session(for: .copilot).lastKnownResult)
        try home.write("source", "workspace")
        await relaunched.startCheck(.copilot)
        relaunched.collapse()
        await relaunched.refreshSettings()?.value
        XCTAssertEqual(relaunched.group(for: .copilot), .needsAttention)
        try Data("{}".utf8).write(to: home.settings)
        await relaunched.refreshSettings()?.value
        XCTAssertEqual(relaunched.group(for: .copilot), .connected)
    }

    func testCheckApplyAndRecheckConnectMCPThenTheHook() throws {
        let home = try CopilotOnboardingHome()
        XCTAssertEqual(try home.connector.copilotAdapter().backupDirectory,
                       home.support.appendingPathComponent("client-backups/copilot", isDirectory: true))
        let context = try home.connector.commandDiscoveryContext(for: .copilot)
        XCTAssertEqual(context.client, .copilot)
        XCTAssertEqual(context.hook.hooksURL, home.hooks)
        XCTAssertEqual(context.hook.backupDirectory,
                       home.support.appendingPathComponent("client-backups/copilot-discovery", isDirectory: true))

        let checked = try home.connector.check(.copilot)
        XCTAssertEqual(checked.outcome, .notConfigured)
        XCTAssertEqual(checked.discovery, .missing)
        XCTAssertNil(checked.failure)
        let plan = try XCTUnwrap(checked.plan)
        XCTAssertTrue(try XCTUnwrap(plan.commandHookPlan).changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.mcp.path))

        let applied = try home.connector.apply(.copilot, plan: plan)
        XCTAssertEqual(applied.outcome, .verifiedConnected)
        XCTAssertEqual(applied.changeStatus, .verifiedAndKept)
        XCTAssertEqual(applied.discovery, .configured)
        XCTAssertNil(applied.failure)
        XCTAssertTrue(try String(contentsOf: home.mcp, encoding: .utf8).contains(#""askkey""#))
        XCTAssertTrue(try context.hook.hasExpectedHook())

        let again = try home.connector.check(.copilot)
        XCTAssertEqual(again.outcome, .verifiedConnected)
        XCTAssertEqual(again.discovery, .configured)
        XCTAssertNil(again.plan)
        XCTAssertTrue(try home.connector.preview(.copilot).connected)
        XCTAssertTrue(try home.connector.connect(.copilot))
    }

    func testAConfiguredEntryKeepsTheBrokerReason() throws {
        let home = try CopilotOnboardingHome()
        _ = try home.connector.apply(.copilot, plan: XCTUnwrap(home.connector.check(.copilot).plan))
        let mcp = try Data(contentsOf: home.mcp)

        try Data().write(to: home.root.appendingPathComponent("broker-down"))
        let unhealthy = try home.connector.check(.copilot)
        XCTAssertEqual(unhealthy.failure, .brokerUnavailable)
        XCTAssertEqual(unhealthy.outcome, .existingConfigUnverified)
        XCTAssertNil(unhealthy.plan)
        XCTAssertEqual(try Data(contentsOf: home.mcp), mcp)
        XCTAssertTrue(try home.connector.commandDiscoveryContext(for: .copilot).hook.hasExpectedHook())
    }

    func testCopilotNotFindingAskKeysEntryIsDefinitiveAndAnUnreadableAnswerIsNot() throws {
        let home = try CopilotOnboardingHome()
        _ = try home.connector.apply(.copilot, plan: XCTUnwrap(home.connector.check(.copilot).plan))
        let mcp = try Data(contentsOf: home.mcp)
        let hooks = try Data(contentsOf: home.hooks)

        for (source, failure) in [("missing", AgentOnboardingFailure.entryNotLoaded), ("garbage", .verificationFailed)] {
            try home.write("source", source)
            let report = try home.connector.check(.copilot)
            XCTAssertEqual(report.failure, failure, source)
            XCTAssertEqual(report.replacesLastKnownResult, failure == .entryNotLoaded, source)
            XCTAssertEqual(report.outcome, .existingConfigUnverified, source)
            // The check still reads the hook and keeps its discovery state.
            XCTAssertEqual(report.discovery, .configured, source)
            XCTAssertNil(report.plan, source)
            XCTAssertEqual(try Data(contentsOf: home.mcp), mcp, source)
            XCTAssertEqual(try Data(contentsOf: home.hooks), hooks, source)
        }
    }

    func testOverrideAndDisabledEntriesAreReportedAndLeftAlone() throws {
        let home = try CopilotOnboardingHome()
        try home.write("source", "workspace")
        let overridden = try home.connector.check(.copilot)
        XCTAssertEqual(overridden.failure, .entryOverridden)
        XCTAssertNil(overridden.plan)

        try home.write("source", "user")
        try FileManager.default.createDirectory(at: home.settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"disabledMcpServers": ["askkey"]}"#.utf8).write(to: home.settings)
        let disabled = try home.connector.check(.copilot)
        XCTAssertEqual(disabled.failure, .entryDisabled)
        XCTAssertNil(disabled.plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.mcp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.hooks.path))
    }

    func testAnEditedHookFileHasItsOwnCopyAndIsLeftAlone() throws {
        let home = try CopilotOnboardingHome()
        let checked = try home.connector.check(.copilot)
        _ = try home.connector.apply(.copilot, plan: XCTUnwrap(checked.plan))
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: home.hooks)) as? [String: Any])
        document["synthetic"] = true
        let edited = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try edited.write(to: home.hooks)

        let report = try home.connector.check(.copilot)
        XCTAssertEqual(report.failure, .customDiscoveryHook)
        XCTAssertEqual(report.discovery, .unavailable)
        XCTAssertNil(report.plan)
        XCTAssertEqual(try Data(contentsOf: home.hooks), edited)
    }

    func testWriterRecoveryErrorsKeepTheirFilesForTheRecoveryNotes() throws {
        let home = try CopilotOnboardingHome()
        let plan = try XCTUnwrap(home.connector.check(.copilot).plan)
        let backup = URL(fileURLWithPath: "/tmp/askkey-synthetic/copilot-mcp-synthetic.bak")
        let preserved = URL(fileURLWithPath: "/tmp/askkey-synthetic/mcp-config.json.synthetic")

        let restore = home.connector.copilotApplyFailure(.restoreFailed(backup: backup), plan: plan)
        XCTAssertEqual(restore.failure, .restoreFailed)
        XCTAssertEqual(restore.changeStatus, .restoreFailed)
        XCTAssertEqual(restore.recoveryFiles, AgentRecoveryFiles(backup: backup, preserved: nil))

        let intervening = home.connector.copilotApplyFailure(
            .interveningWriter(preserved: preserved, backup: backup), plan: plan
        )
        XCTAssertEqual(intervening.failure, .restoreFailed)
        XCTAssertEqual(intervening.changeStatus, .restoreFailed)
        XCTAssertEqual(intervening.recoveryFiles, AgentRecoveryFiles(backup: backup, preserved: preserved))

        let removed = home.connector.copilotApplyFailure(.verificationFailed("broker_unhealthy"), plan: plan)
        XCTAssertEqual(removed.failure, .brokerUnavailable)
        XCTAssertEqual(removed.changeStatus, .restored)
        XCTAssertNil(removed.recoveryFiles)

        let untrusted = home.connector.copilotApplyFailure(.untrustedHelper, plan: plan)
        XCTAssertEqual(untrusted.failure, .helperMismatch)
        XCTAssertEqual(untrusted.changeStatus, .notWritten)
    }

    @MainActor
    func testTheCoordinatorKeepsRecoveryFilesAcrossARecheck() async throws {
        let files = AgentRecoveryFiles(
            backup: URL(fileURLWithPath: "/tmp/askkey-synthetic/copilot-mcp-synthetic.bak"),
            preserved: URL(fileURLWithPath: "/tmp/askkey-synthetic/mcp-config.json.synthetic")
        )
        let plan = AgentOnboardingPlan(
            client: .copilot, createdAt: .distantPast, targetIdentity: "GitHub Copilot", scopeSummary: "",
            configurationPresent: false, verifiesOnly: false, preconditionSummary: ""
        )
        let coordinator = AgentOnboardingCoordinator(operations: .init(
            check: { _, _ in
                AgentCheckReport(outcome: .notConfigured, targetSummary: "GitHub Copilot", plan: plan, failure: nil,
                                 discovery: .missing)
            },
            apply: { _, _, _ in
                AgentApplyReport(outcome: .notConfigured, changeStatus: .restoreFailed, failure: .restoreFailed,
                                 targetSummary: "GitHub Copilot", recoveryFiles: files)
            },
            authenticate: { .confirmed }
        ))
        await coordinator.startCheck(.copilot)
        await coordinator.confirm(.copilot)
        XCTAssertEqual(coordinator.session(for: .copilot).attempt.phase, .recoveryRequired)
        XCTAssertEqual(coordinator.session(for: .copilot).attempt.recoveryFiles, files)
        await coordinator.startCheck(.copilot)
        let session = coordinator.session(for: .copilot)
        XCTAssertEqual(session.attempt.phase, .recoveryRequired)
        XCTAssertEqual(session.attempt.recoveryFiles, files)
        XCTAssertTrue(AgentAccessPresentation(client: .copilot, session: session).offersRecoveryNotes)
    }

    func testCopilotAdapterErrorsMapToOnboardingFailures() {
        let cases: [(CopilotMCPError, AgentOnboardingFailure)] = [
            (.notInstalled, .cliMissing),
            (.unsupportedVersion, .unsupportedVersion),
            (.unsafeConfiguration, .unsafeConfig),
            (.invalidConfiguration, .illegalConfig),
            (.untrustedHelper, .helperMismatch),
            (.conflictingEntry, .nameConflict),
            (.disabledEntry, .entryDisabled),
            (.overriddenEntry, .entryOverridden),
            (.configurationChanged, .planChanged),
            (.writeFailed, .unsafeConfig),
            (.restoreFailed(backup: nil), .restoreFailed),
            (.cancelled, .cancelled),
            (.timeout, .timedOut),
            (.processFailed, .communicationFailed),
            (.verificationFailed("helper_signature"), .helperMismatch),
            (.verificationFailed("entry_overridden"), .entryOverridden),
            (.verificationFailed("entry_disabled"), .entryDisabled),
            (.verificationFailed("client_mismatch"), .verificationFailed),
        ]
        for (error, failure) in cases {
            XCTAssertEqual(AgentOnboardingFailure.from(error), failure, "\(error)")
        }
    }
}

/// An isolated home with a synthetic Copilot CLI and Ask Key helper. The
/// CLI answers `mcp get askkey --json` from the user file, or as another
/// source when `source` says so; `missing` answers "not found" and
/// `garbage` gives output that does not parse.
private final class CopilotOnboardingHome {
    let root: URL
    let home: URL
    let support: URL
    let helper: URL

    var mcp: URL { home.appendingPathComponent(".copilot/mcp-config.json") }
    var settings: URL { home.appendingPathComponent(".copilot/settings.json") }
    var hooks: URL { home.appendingPathComponent(".copilot/hooks/askkey-discovery.json") }

    var connector: AgentClientConnector {
        AgentClientConnector(home: home, supportDirectory: support, helperURL: helper)
    }

    init() throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("ak-copilot-ui-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        support = root.appendingPathComponent("support")
        helper = root.appendingPathComponent("askkey")
        let cli = home.appendingPathComponent(".local/bin/copilot")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        try write("source", "user")
        try install(cli, script: """
        #!/bin/sh
        [ "$HOME" = '\(home.path)' ] || exit 90
        case "$*" in
          --version) printf 'GitHub Copilot CLI 1.0.122.\\n'; exit 0;;
          "mcp get --help") printf 'Usage: copilot mcp get [options] <name>\\n  --json  Output JSON\\n'; exit 0;;
          "mcp list --help") printf 'Usage: copilot mcp list [options]\\n  --json  Output JSON\\n'; exit 0;;
          "mcp get askkey --json")
            source=$(cat "$HOME/source")
            [ "$source" = missing ] && { printf 'Error: Server "askkey" not found.\\n' >&2; exit 1; }
            [ "$source" = garbage ] && { printf 'askkey\\n  Type: local\\n'; exit 0; }
            if [ "$source" != user ] || grep -q '"askkey"' "$HOME/.copilot/mcp-config.json" 2>/dev/null; then
              printf '{"askkey":{"tools":["*"],"source":"%s","command":"%s","args":["mcp"],"enabled":true}}\\n' \\
                "$source" '\(helper.path)'
              exit 0
            fi
            printf 'Error: Server "askkey" not found.\\n' >&2; exit 1;;
        esac
        exit 64
        """)
        let health = try JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        try install(helper, script: """
        #!/bin/sh
        case "$1" in
          hook) printf '%s\\n' '{"protocolVersion":1,"clients":["copilot"]}';;
          mcp)
            cat > /dev/null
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

    func write(_ name: String, _ value: String) throws {
        try Data(value.utf8).write(to: home.appendingPathComponent(name))
    }

    private func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
