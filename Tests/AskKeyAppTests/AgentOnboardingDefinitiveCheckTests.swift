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
        // entry before it reads the hook.
        let disabled = AgentCheckReport(outcome: .notConfigured, targetSummary: "GitHub Copilot", plan: nil,
                                        failure: .from(CopilotMCPError.disabledEntry), discovery: .unavailable)
        let run = await connectedThenRecheckCancelled(.copilot) { disabled }
        XCTAssertEqual(run.failed.status, .needsAttention)
        XCTAssertEqual(run.session.lastKnownResult, AgentLastKnownResult(
            outcome: .notConfigured, checkedAt: failedAt, targetSummary: "GitHub Copilot", discovery: .unavailable
        ))
        XCTAssertEqual(run.session.attempt.phase, .explanation)
        XCTAssertNil(run.session.attempt.failure)
        XCTAssertEqual(run.cancelled.status, .notConnected)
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

    func testADisabledCodexHookOutlivesACancelledRecheck() async {
        // Codex reports its own disabled hook as discovery readiness with a
        // plan to enable it again, not as a failure.
        let disabled = AgentCheckReport(outcome: .configuredUnverified, targetSummary: "Codex",
                                        plan: samplePlan(.codex), failure: nil, discovery: .disabled)
        let run = await connectedThenRecheckCancelled(.codex) { disabled }
        XCTAssertEqual(run.failed.status, .needsAttention)
        XCTAssertEqual(run.session.lastKnownResult?.discovery, .disabled)
        XCTAssertEqual(run.session.lastKnownResult?.checkedAt, failedAt)
        XCTAssertEqual(run.session.attempt.phase, .readyToConfirm)
        XCTAssertEqual(run.cancelled.status, .needsAttention)
    }

    func testEveryClientKeepsADefinitiveResultOverConnected() async {
        // One definitive result each client's check can report, in the shape it reports it.
        let cases: [(AgentClient, AgentKnownOutcome, any Error, CredentialDiscoveryReadiness)] = [
            (.claudeCode, .configuredUnverified, CommandDiscoveryHookConfigurationError.hooksDisabled, .disabled),
            (.codex, .configuredUnverified, CodexDiscoveryHookConfigurationError.multipleExpectedHooks, .unavailable),
            (.cursor, .configuredUnverified, CommandDiscoveryHookConfigurationError.customHookMismatch, .unavailable),
            (.grok, .configuredUnverified, CommandDiscoveryHookConfigurationError.multipleExpectedHooks, .unavailable),
            (.copilot, .notConfigured, CopilotMCPError.overriddenEntry, .unavailable),
            (.antigravity, .existingConfigUnverified, AntigravityMCPError.verificationFailed("configuration_disabled"),
             .unavailable),
            (.opencode, .existingConfigUnverified, OpenCodeMCPError.verificationFailed("client_override"), .notOffered),
        ]
        XCTAssertEqual(Set(cases.map { $0.0 }), Set(AgentClient.allCases))
        for (client, outcome, error, discovery) in cases {
            let report = AgentCheckReport(outcome: outcome, targetSummary: client.rawValue, plan: nil,
                                          failure: .from(error), discovery: discovery)
            XCTAssertEqual(report.failure?.isDefinitiveCheckResult, true, client.rawValue)
            let run = await connectedThenRecheckCancelled(client) { report }
            XCTAssertEqual(run.session.lastKnownResult?.outcome, outcome, client.rawValue)
            XCTAssertEqual(run.session.lastKnownResult?.checkedAt, failedAt, client.rawValue)
            XCTAssertNotEqual(run.cancelled.status, .connected, client.rawValue)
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
        let connected = AgentLastKnownResult(outcome: .verifiedConnected, checkedAt: connectedAt,
                                             targetSummary: "GitHub Copilot", discovery: .configured)
        // The Broker is down: `CommandHookOnboardingSetup.check` keeps the reason.
        let brokerDown = AgentCheckReport(
            outcome: .existingConfigUnverified, targetSummary: "GitHub Copilot", plan: nil,
            failure: .from(CopilotMCPError.verificationFailed("broker_unhealthy")), discovery: .unavailable
        )
        let reported = await connectedThenRecheckCancelled(.copilot) { brokerDown }
        XCTAssertEqual(reported.failed.status, .needsAttention)
        XCTAssertEqual(reported.session.lastKnownResult, connected)
        XCTAssertEqual(reported.cancelled.status, .connected)

        let thrown = await connectedThenRecheckCancelled(.copilot) { throw CopilotMCPError.timeout }
        XCTAssertEqual(thrown.failed.status, .needsAttention)
        XCTAssertEqual(thrown.session.lastKnownResult, connected)
        XCTAssertEqual(thrown.cancelled.status, .connected)
    }

    func testCheckFailuresAreClassifiedInOnePlace() {
        let definitive: [any Error] = [
            ClaudeCodeMCPError.conflictingEntry, ClaudeCodeMCPError.conflictingScope,
            AgentOnboardingFailure.customDiscoveryHook,
            CodexDiscoveryHookConfigurationError.customHookMismatch,
            CodexDiscoveryHookConfigurationError.multipleExpectedHooks,
            CommandDiscoveryHookConfigurationError.customHookMismatch,
            CommandDiscoveryHookConfigurationError.multipleExpectedHooks,
            CommandDiscoveryHookConfigurationError.ownedFileConflict,
            CommandDiscoveryHookConfigurationError.hooksDisabled,
            CopilotMCPError.conflictingEntry, CopilotMCPError.disabledEntry, CopilotMCPError.overriddenEntry,
            CopilotMCPError.verificationFailed("entry_disabled"), CopilotMCPError.verificationFailed("entry_overridden"),
            AntigravityMCPError.conflictingEntry, AntigravityMCPError.disabledEntry,
            AntigravityMCPError.verificationFailed("configuration_disabled"),
            AntigravityMCPError.verificationFailed("configuration_conflict"),
            OpenCodeMCPError.ambiguousConfiguration, OpenCodeMCPError.conflictingEntry,
            OpenCodeMCPError.duplicateEntry, OpenCodeMCPError.disabledEntry,
            OpenCodeMCPError.verificationFailed("configuration_disabled"),
            OpenCodeMCPError.verificationFailed("configuration_conflict"),
            OpenCodeMCPError.verificationFailed("client_override"),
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
            CodexDiscoveryHookConfigurationError.invalidHooksFile,
            CommandDiscoveryIntegrationError.helperUnsupported,
            CommandDiscoveryHookConfigurationError.invalidHooksFile,
            CommandDiscoveryHookConfigurationError.unsafeBackupDirectory,
            CopilotMCPError.notInstalled, CopilotMCPError.unsupportedVersion, CopilotMCPError.timeout,
            CopilotMCPError.processFailed, CopilotMCPError.verificationFailed("broker_unhealthy"),
            AntigravityMCPError.timeout, AntigravityMCPError.verificationFailed("helper_signature"),
            OpenCodeMCPError.timeout, OpenCodeMCPError.verificationFailed("client_unreadable"),
            CursorMCPError.invalidJSON, CursorMCPError.readbackFailed,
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

    /// Connected, then `second`, then a re-check that is cancelled while it
    /// runs. The cancelled re-check answers Connected late; the row ignores it.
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

        await coordinator.startCheck(client)
        XCTAssertEqual(presentation(coordinator, client).status, .connected, client.rawValue)
        clock.now = failedAt
        await coordinator.startCheck(client)
        let failed = presentation(coordinator, client)

        clock.now = Date(timeIntervalSince1970: 1_700_000_200)
        let recheck = Task { await coordinator.startCheck(client) }
        await waitUntil { coordinator.session(for: client).attempt.phase == .checking }
        coordinator.cancelCheck(client)
        gate.release()
        await recheck.value
        return Run(failed: failed, session: coordinator.session(for: client),
                   cancelled: presentation(coordinator, client))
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

    private func samplePlan(_ client: AgentClient) -> AgentOnboardingPlan {
        AgentOnboardingPlan(client: client, createdAt: Date(timeIntervalSince1970: 1), targetIdentity: client.rawValue,
                            scopeSummary: "scope", configurationPresent: true, verifiesOnly: false,
                            preconditionSummary: "backup")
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
