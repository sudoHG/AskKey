import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyIntegrations

/// A definitive failed check replaces a row's earlier Connected state, even
/// when a later re-check is cancelled (#416). An inconclusive failure keeps
/// the earlier success, as `AgentOnboardingReviewRepairTests` requires.
@MainActor
final class AgentOnboardingDefinitiveCheckTests: AskKeyAppTestCase {
    private let connectedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private let failedAt = Date(timeIntervalSince1970: 1_700_000_100)

    func testADisabledCommandHookEntryOutlivesACancelledRecheck() async {
        // `CommandHookOnboardingSetup.check` stops at a disabled Copilot
        // entry before it reads the hook, and reports it as not configured.
        let disabled = AgentCheckReport(outcome: .notConfigured, targetSummary: "GitHub Copilot", plan: nil,
                                        failure: .from(CopilotMCPError.disabledEntry), discovery: .unavailable)
        let run = await connectedThenRecheckCancelled(.copilot) { disabled }
        XCTAssertEqual(run.failed.status, .needsAttention)
        XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
            outcome: .existingConfigUnverified, checkedAt: failedAt, targetSummary: "GitHub Copilot",
            discovery: .unavailable
        ))
        XCTAssertEqual(run.session.attempt.phase, .explanation)
        XCTAssertNil(run.session.attempt.failure)
        XCTAssertEqual(run.cancelled.status, .needsAttention)
    }

    func testACustomizedCodexHookOutlivesACancelledRecheck() async {
        // Codex's native hook status reads the hook file first and rejects
        // an edited Ask Key rule; `CodexOnboardingSetup.check` reports it.
        let customized = AgentCheckReport(
            outcome: .configuredUnverified, targetSummary: "Codex", plan: nil,
            failure: .from(CodexDiscoveryHookConfigurationError.customHookMismatch), discovery: .unavailable
        )
        let run = await connectedThenRecheckCancelled(.codex) { customized }
        XCTAssertEqual(run.failed.status, .needsAttention)
        XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
            outcome: .configuredUnverified, checkedAt: failedAt, targetSummary: "Codex", discovery: .unavailable
        ))
        XCTAssertEqual(run.session.attempt.phase, .explanation)
        XCTAssertEqual(run.cancelled.status, .needsAttention)
    }

    func testACodexHookStateReadNextToABrokerOutageOutlivesACancelledRecheck() async {
        // With the Broker down, `CodexOnboardingSetup.check` reports the
        // existing MCP entry as unverified next to the hook state it read.
        for discovery in [CredentialDiscoveryReadiness.disabled, .missing, .untrusted] {
            let mixed = AgentCheckReport(outcome: .existingConfigUnverified, targetSummary: "Codex", plan: nil,
                                         failure: .verificationFailed, discovery: discovery)
            let run = await connectedThenRecheckCancelled(.codex) { mixed }
            XCTAssertEqual(run.failed.status, .needsAttention, "\(discovery)")
            XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
                outcome: .existingConfigUnverified, checkedAt: failedAt, targetSummary: "Codex", discovery: discovery
            ), "\(discovery)")
            XCTAssertEqual(run.session.attempt.phase, .explanation, "\(discovery)")
            XCTAssertEqual(run.cancelled.status, .needsAttention, "\(discovery)")
        }
    }

    func testEveryClientKeepsADefinitiveResultOverConnected() async {
        // One definitive result each client's check can report, in the shape it reports it.
        let cases: [(AgentClient, AgentKnownOutcome, any Error, CredentialDiscoveryReadiness)] = [
            (.claudeCode, .configuredUnverified, CommandDiscoveryHookConfigurationError.hooksDisabled, .disabled),
            (.codex, .configuredUnverified, CodexDiscoveryHookConfigurationError.multipleExpectedHooks, .unavailable),
            (.cursor, .notConfigured, CursorMCPError.invalidJSON, .unavailable),
            (.grok, .configuredUnverified, CommandDiscoveryHookConfigurationError.multipleExpectedHooks, .unavailable),
            (.copilot, .notConfigured, CopilotMCPError.overriddenEntry, .unavailable),
            (.antigravity, .existingConfigUnverified, AntigravityMCPError.verificationFailed("configuration_disabled"),
             .unavailable),
            (.opencode, .existingConfigUnverified, OpenCodeMCPError.verificationFailed("client_mismatch"), .notOffered),
        ]
        XCTAssertEqual(Set(cases.map { $0.0 }), Set(AgentClient.allCases))
        for (client, outcome, error, discovery) in cases {
            let report = AgentCheckReport(outcome: outcome, targetSummary: client.rawValue, plan: nil,
                                          failure: .from(error), discovery: discovery)
            XCTAssertEqual(report.failure?.isDefinitiveCheckResult, true, client.rawValue)
            let run = await connectedThenRecheckCancelled(client) { report }
            XCTAssertEqual(run.session.lastKnownResult?.outcome,
                           outcome == .notConfigured ? .existingConfigUnverified : outcome, client.rawValue)
            XCTAssertEqual(run.session.lastKnownResult?.checkedAt, failedAt, client.rawValue)
            XCTAssertEqual(run.cancelled.status, .needsAttention, client.rawValue)
        }
    }

    func testACodexEntryTurnedOffOrEditedOutlivesACancelledRecheck() async throws {
        // A real setup reads as Connected, then the user edits `[mcp_servers.askkey]`.
        let fixture = try CodexSetupFixture(nativeMode: .missing)
        defer { fixture.close() }
        try fixture.connect()
        let connected = try String(contentsOf: fixture.mcp.configURL, encoding: .utf8)
        let edits: [(String, AgentOnboardingFailure)] = [
            (connected + "enabled = false\n", .entryDisabled),
            (connected.replacingOccurrences(of: fixture.mcp.helperURL.path, with: "/usr/bin/true"), .nameConflict),
        ]
        for (config, failure) in edits {
            try fixture.writeConfig(config)
            let report = try CodexOnboardingSetup.check(
                mcp: fixture.mcp, hook: fixture.hook, native: fixture.native, plan: fixture.plan
            )
            XCTAssertEqual(report.failure, failure, config)
            let run = await connectedThenRecheckCancelled(.codex) { report }
            assertReplacesConnected(run, .codex, report)
        }
    }

    func testAnEditedCursorEntryOutlivesACancelledRecheck() async throws {
        let fixture = try CursorCommandFixture()
        defer { fixture.close() }
        let plan = try XCTUnwrap(fixture.connector.check(.cursor).plan)
        XCTAssertEqual(try fixture.connector.apply(.cursor, plan: plan).outcome, .verifiedConnected)
        XCTAssertEqual(try fixture.connector.check(.cursor).outcome, .verifiedConnected)
        try Data(#"{"mcpServers":{"askkey":{"command":"/usr/bin/true","args":["mcp"]}}}"#.utf8).write(to: fixture.mcpURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                              ofItemAtPath: fixture.mcpURL.path)

        let report = try fixture.connector.check(.cursor)

        XCTAssertEqual(report.failure, .nameConflict)
        let run = await connectedThenRecheckCancelled(.cursor) { report }
        assertReplacesConnected(run, .cursor, report)
    }

    func testARemoteOrEditedGrokEntryOutlivesACancelledRecheckAndAnUnprovenOneDoesNot() async throws {
        // Connected comes from the harness: a real one needs the official
        // CLI's `mcp list` and `mcp doctor`. The failed check is the connector's.
        let home = try GrokOnboardingHome()
        let edits = [
            "[mcp_servers.askkey]\nurl = \"https://mcp.example.invalid/askkey\"\n",
            "[mcp_servers.askkey]\ncommand = \"/usr/bin/true\"\nargs = [\"mcp\"]\nenabled = true\n",
        ]
        for config in edits {
            try home.writeConfig(config)
            let report = try home.connector.check(.grok)
            XCTAssertEqual(report.failure, .nameConflict, config)
            let run = await connectedThenRecheckCancelled(.grok) { report }
            assertReplacesConnected(run, .grok, report)
        }

        try home.writeConfig("[mcp_servers]\naskkey = { command = \"\(home.helper.path)\", args = [\"mcp\"] }\n")
        let unproven = try home.connector.check(.grok)
        XCTAssertEqual(unproven.failure, .verificationFailed)
        let run = await connectedThenRecheckCancelled(.grok) { unproven }
        XCTAssertEqual(run.session.lastKnownResult?.outcome, .verifiedConnected)
        XCTAssertEqual(run.session.lastKnownResult?.checkedAt, connectedAt)
        XCTAssertEqual(run.cancelled.status, .connected)
    }

    func testEachClientsProvenEntryProblemIsDefinitive() {
        func failure(_ check: () throws -> Bool) -> AgentOnboardingFailure? {
            do {
                return try check() ? nil : .verificationFailed
            } catch let problem as CommandHookOnboardingSetup.ProvenEntryProblem {
                return problem.failure
            } catch {
                return .from(error)
            }
        }
        XCTAssertEqual(CodexOnboardingSetup.failure(for: .disabled), .entryDisabled)
        XCTAssertEqual(CodexOnboardingSetup.failure(for: .different), .nameConflict)
        XCTAssertEqual(CodexOnboardingSetup.failure(for: .matching), .verificationFailed)
        XCTAssertEqual(CodexOnboardingSetup.failure(for: .unknown), .verificationFailed)

        func cursor(config: Bool, broker: Bool) -> CursorMCPConnectionStatus {
            CursorMCPConnectionStatus(connected: config && broker, configReady: config, helperReady: true,
                                      protocolReady: config, brokerHealthy: broker)
        }
        XCTAssertEqual(failure { try AgentClientConnector.cursorConnected(cursor(config: false, broker: true)) },
                       .nameConflict)
        XCTAssertEqual(failure { try AgentClientConnector.cursorConnected(cursor(config: true, broker: false)) },
                       .verificationFailed)
        XCTAssertNil(failure { try AgentClientConnector.cursorConnected(cursor(config: true, broker: true)) })

        let grok: [(String, AgentOnboardingFailure?)] = [
            ("remote_connector", .nameConflict), ("command_mismatch", .nameConflict),
            ("not_configured", .verificationFailed), ("list_unavailable", .verificationFailed),
            ("list_mismatch", .verificationFailed), ("doctor_unhealthy", .verificationFailed),
            ("broker_unhealthy", .verificationFailed), ("ok", nil),
        ]
        for (reason, expected) in grok {
            let status = GrokCLIConnectResult(connected: reason == "ok", reason: reason, diff: "", listJSON: "",
                                              doctorJSON: "", helperVersion: "")
            XCTAssertEqual(failure { try AgentClientConnector.grokConnected(status) }, expected, reason)
        }

        let copilot: [(String, AgentOnboardingFailure?)] = [
            ("entry_not_loaded", .entryNotLoaded), ("client_mismatch", .verificationFailed),
            ("entry_disabled", .entryDisabled), ("broker_unhealthy", .brokerUnavailable), ("ok", nil),
        ]
        for (reason, expected) in copilot {
            let status = CopilotMCPConnectionStatus(
                connected: reason == "ok", reason: reason,
                installation: CopilotInstallation(cliVersion: "1.0.122", vscodeVersion: nil), helperVersion: ""
            )
            XCTAssertEqual(failure { try AgentClientConnector.copilotConnected(status) }, expected, reason)
        }
        for proven in [AgentOnboardingFailure.entryDisabled, .nameConflict, .entryNotLoaded] {
            XCTAssertTrue(proven.isDefinitiveCheckResult, "\(proven)")
        }
    }

    func testAThrownDefinitiveFailureStillReplacesConnected() async {
        // `CodexOnboardingSetup.check` lets the hook preview throw, for
        // example when the file changed after the native status read it.
        let run = await connectedThenRecheckCancelled(.codex) {
            throw CodexDiscoveryHookConfigurationError.customHookMismatch
        }
        XCTAssertEqual(run.failed.status, .needsAttention)
        XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
            outcome: .existingConfigUnverified, checkedAt: failedAt, targetSummary: "Codex"
        ))
        XCTAssertEqual(run.cancelled.status, .needsAttention)
    }

    func testAnInconclusiveFailureKeepsConnectedThroughACancelledRecheck() async {
        let cases: [(AgentClient, @Sendable () throws -> AgentCheckReport)] = [
            // The Broker is down: `CommandHookOnboardingSetup.check` keeps the reason.
            (.copilot, {
                AgentCheckReport(outcome: .existingConfigUnverified, targetSummary: "GitHub Copilot", plan: nil,
                                 failure: .from(CopilotMCPError.verificationFailed("broker_unhealthy")),
                                 discovery: .unavailable)
            }),
            (.copilot, { throw CopilotMCPError.timeout }),
            // The Broker is down and Codex's hook is enabled: nothing is proven wrong.
            (.codex, {
                AgentCheckReport(outcome: .existingConfigUnverified, targetSummary: "Codex", plan: nil,
                                 failure: .verificationFailed, discovery: .enabled)
            }),
            // Both OpenCode files have an `mcp` section; the row warns and offers no write.
            (.opencode, {
                AgentCheckReport(outcome: .notConfigured, targetSummary: "OpenCode", plan: nil,
                                 failure: .from(OpenCodeMCPError.ambiguousConfiguration), discovery: .notOffered)
            }),
        ]
        for (client, second) in cases {
            let run = await connectedThenRecheckCancelled(client, second: second)
            XCTAssertEqual(run.failed.status, .needsAttention, client.rawValue)
            XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
                outcome: .verifiedConnected, checkedAt: connectedAt, targetSummary: client.rawValue,
                discovery: readyDiscovery(client)
            ), client.rawValue)
            XCTAssertNil(run.session.plan, client.rawValue)
            XCTAssertEqual(run.cancelled.status, .connected, client.rawValue)
            if client == .opencode {
                XCTAssertEqual(run.failed.detail, AgentOnboardingCopy.message(
                    for: .opencode, failure: .ambiguousConfiguration, change: .notWritten
                ))
            }
        }
    }

    func testOnlyAnObservedDiscoveryGapMakesATransientFailureDefinitive() {
        func report(_ failure: AgentOnboardingFailure?, _ discovery: CredentialDiscoveryReadiness?,
                    _ outcome: AgentKnownOutcome = .existingConfigUnverified) -> AgentCheckReport {
            AgentCheckReport(outcome: outcome, targetSummary: "Codex", plan: nil, failure: failure, discovery: discovery)
        }
        XCTAssertTrue(report(nil, .enabled).replacesLastKnownResult)
        for discovery in [CredentialDiscoveryReadiness.disabled, .missing, .untrusted] {
            XCTAssertTrue(report(.verificationFailed, discovery).replacesLastKnownResult, "\(discovery)")
            XCTAssertTrue(report(.brokerUnavailable, discovery).replacesLastKnownResult, "\(discovery)")
        }
        for discovery in [CredentialDiscoveryReadiness.enabled, .configured, .unavailable, .notOffered, nil] {
            XCTAssertFalse(report(.verificationFailed, discovery).replacesLastKnownResult, "\(String(describing: discovery))")
            XCTAssertTrue(report(.entryDisabled, discovery).replacesLastKnownResult, "\(String(describing: discovery))")
        }

        XCTAssertEqual(report(.entryDisabled, .unavailable, .notConfigured).lastKnownResult(checkedAt: failedAt),
                       AgentLastKnownResult(outcome: .existingConfigUnverified, checkedAt: failedAt,
                                            targetSummary: "Codex", discovery: .unavailable))
        XCTAssertEqual(report(.verificationFailed, .missing, .notConfigured).lastKnownResult(checkedAt: failedAt).outcome,
                       .notConfigured)
        XCTAssertEqual(report(nil, .missing, .notConfigured).lastKnownResult(checkedAt: failedAt).outcome, .notConfigured)
    }

    func testCheckFailuresAreClassifiedInOnePlace() {
        XCTAssertEqual(AgentOnboardingFailure.from(CursorMCPError.invalidJSON), .malformedConfig)
        XCTAssertEqual(AgentOnboardingFailure.from(OpenCodeMCPError.verificationFailed("client_mismatch")), .entryNotLoaded)
        let definitive: [any Error] = [
            ClaudeCodeMCPError.conflictingEntry, ClaudeCodeMCPError.conflictingScope,
            AgentOnboardingFailure.customDiscoveryHook,
            CodexDiscoveryHookConfigurationError.customHookMismatch,
            CodexDiscoveryHookConfigurationError.multipleExpectedHooks,
            CommandDiscoveryHookConfigurationError.customHookMismatch,
            CommandDiscoveryHookConfigurationError.multipleExpectedHooks,
            CommandDiscoveryHookConfigurationError.ownedFileConflict,
            CommandDiscoveryHookConfigurationError.hooksDisabled,
            CursorMCPError.invalidJSON,
            CopilotMCPError.conflictingEntry, CopilotMCPError.disabledEntry, CopilotMCPError.overriddenEntry,
            CopilotMCPError.verificationFailed("entry_disabled"), CopilotMCPError.verificationFailed("entry_overridden"),
            AntigravityMCPError.conflictingEntry, AntigravityMCPError.disabledEntry,
            AntigravityMCPError.verificationFailed("configuration_disabled"),
            AntigravityMCPError.verificationFailed("configuration_conflict"),
            OpenCodeMCPError.conflictingEntry, OpenCodeMCPError.duplicateEntry, OpenCodeMCPError.disabledEntry,
            OpenCodeMCPError.verificationFailed("configuration_disabled"),
            OpenCodeMCPError.verificationFailed("configuration_conflict"),
            OpenCodeMCPError.verificationFailed("client_override"),
            OpenCodeMCPError.verificationFailed("client_mismatch"),
        ]
        let inconclusive: [any Error] = [
            AgentOnboardingFailure.cancelled,
            ClaudeCodeMCPError.missingExecutable, ClaudeCodeMCPError.unreadableConfiguration,
            ClaudeCodeMCPError.timeout, ClaudeCodeMCPError.processFailed,
            ClaudeCodeMCPError.verificationFailed("broker_unhealthy"),
            ClaudeCodeMCPError.verificationFailed("helper_signature"),
            CodexNativeHookClientError.cliMissing, CodexNativeHookClientError.timedOut,
            CodexNativeHookClientError.communicationFailed, CodexNativeHookClientError.unsupported,
            CodexUserMCPError.connectionFailed("broker"), CodexUserMCPError.connectionFailed("helper"),
            CodexUserMCPError.illegalConfig, CodexUserMCPError.unsafeConfigFile,
            CodexDiscoveryHookConfigurationError.invalidHooksFile, CodexDiscoveryHookConfigurationError.fileTooLarge,
            CommandDiscoveryIntegrationError.helperUnsupported,
            CommandDiscoveryHookConfigurationError.invalidHooksFile,
            CommandDiscoveryHookConfigurationError.invalidExpectedHooks,
            CommandDiscoveryHookConfigurationError.fileTooLarge,
            CommandDiscoveryHookConfigurationError.unsafeBackupDirectory,
            CursorMCPError.readbackFailed,
            CopilotMCPError.notInstalled, CopilotMCPError.unsupportedVersion, CopilotMCPError.invalidConfiguration,
            CopilotMCPError.timeout, CopilotMCPError.processFailed, CopilotMCPError.verificationFailed("broker_unhealthy"),
            CopilotMCPError.verificationFailed("client_mismatch"),
            AntigravityMCPError.invalidConfiguration, AntigravityMCPError.timeout,
            AntigravityMCPError.verificationFailed("helper_signature"),
            AntigravityMCPError.verificationFailed("client_mismatch"),
            OpenCodeMCPError.ambiguousConfiguration, OpenCodeMCPError.invalidConfiguration, OpenCodeMCPError.timeout,
            OpenCodeMCPError.verificationFailed("client_unreadable"),
            GrokCLIAdapterError.invalidConfig, GrokCLIAdapterError.verificationFailed("broker unavailable"),
        ]
        for error in definitive {
            XCTAssertTrue(AgentOnboardingFailure.from(error).isDefinitiveCheckResult, "\(error)")
        }
        for error in inconclusive {
            XCTAssertFalse(AgentOnboardingFailure.from(error).isDefinitiveCheckResult, "\(error)")
        }
    }

    private struct Run {
        /// The row right after the failed check.
        let failed: AgentAccessPresentation
        /// The session after the next re-check was cancelled.
        let session: AgentClientOnboardingSession
        let cancelled: AgentAccessPresentation
    }

    /// The sequence a user can take: Check this Mac (Connected), Check again
    /// (`second`), then Check again and Cancel check while it runs. The
    /// cancelled re-check answers Connected late; the row ignores it.
    private func connectedThenRecheckCancelled(
        _ client: AgentClient,
        second: @escaping @Sendable () throws -> AgentCheckReport
    ) async -> Run {
        let connected = AgentCheckReport(outcome: .verifiedConnected, targetSummary: client.rawValue, plan: nil,
                                         failure: nil, discovery: readyDiscovery(client))
        let gate = CheckGate()
        let checks = CheckCounter()
        let clock = TestClock(connectedAt)
        let coordinator = AgentOnboardingCoordinator(operations: .init(
            check: { _, _ in
                switch checks.next() {
                case 1: return connected
                case 2: return try second()
                default:
                    await gate.wait()
                    return connected
                }
            },
            apply: { _, _, _ in throw AgentOnboardingFailure.cancelled },
            authenticate: { .cancelled }
        ), clock: { clock.now })

        coordinator.explain(client)
        await coordinator.startCheck(client)
        XCTAssertEqual(presentation(coordinator, client).status, .connected, client.rawValue)
        clock.now = failedAt
        await coordinator.startCheck(client)
        let failed = presentation(coordinator, client)
        // The row offers Check again only outside confirmation and writes.
        let phase = coordinator.session(for: client).attempt.phase
        XCTAssertNotEqual(phase, .readyToConfirm, client.rawValue)
        XCTAssertFalse(phase.isInFlight, client.rawValue)

        clock.now = Date(timeIntervalSince1970: 1_700_000_200)
        let recheck = Task { await coordinator.startCheck(client) }
        await waitUntil { coordinator.session(for: client).attempt.phase == .checking }
        coordinator.cancelCheck(client)
        gate.release()
        await recheck.value
        return Run(failed: failed, session: coordinator.session(for: client),
                   cancelled: presentation(coordinator, client))
    }

    /// A check that proved the entry wrong leads the row with that entry's
    /// failure and replaces Connected; the cancelled re-check leaves it.
    private func assertReplacesConnected(_ run: Run, _ client: AgentClient, _ report: AgentCheckReport,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let failure = report.failure ?? .verificationFailed
        XCTAssertEqual(run.failed.status, .needsAttention, file: file, line: line)
        XCTAssertEqual(run.failed.headline, appLocalizedFormat("%@ needs attention", client.rawValue),
                       file: file, line: line)
        XCTAssertEqual(run.failed.detail, AgentOnboardingCopy.message(for: client, failure: failure, change: .notWritten),
                       file: file, line: line)
        XCTAssertEqual(run.session.lastKnownResult, report.lastKnownResult(checkedAt: failedAt), file: file, line: line)
        XCTAssertEqual(run.session.attempt.phase, .explanation, file: file, line: line)
        XCTAssertEqual(run.cancelled.status, .needsAttention, file: file, line: line)
    }

    private func presentation(_ coordinator: AgentOnboardingCoordinator,
                              _ client: AgentClient) -> AgentAccessPresentation {
        AgentAccessPresentation(client: client, session: coordinator.session(for: client))
    }

    private func readyDiscovery(_ client: AgentClient) -> CredentialDiscoveryReadiness {
        switch client {
        case .codex: return .enabled
        case .opencode: return .notOffered
        case .claudeCode, .cursor, .grok, .copilot, .antigravity: return .configured
        }
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for condition")
    }
}

private final class TestClock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private final class CheckCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// Holds a check until released; a release before the wait lets it through.
private final class CheckGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock {
                if released { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }
}
