import Foundation
import XCTest
@testable import AskKeyAppKit

@MainActor
final class AgentAccessGroupingTests: AskKeyAppTestCase {
    func testGroupOrderAndPinnedDetailsUntilCollapse() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { client in
            switch client {
            case .claudeCode, .cursor, .copilot: return .init(status: .connected)
            case .codex: return .init(status: .needsAttention)
            case .grok: return .init(status: .notConnected)
            default: return .init(status: .notFound)
            }
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        XCTAssertNil(coordinator.group(for: .cursor))
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(AgentAccessStatus.allCases, [.needsAttention, .connected, .notConnected, .notFound])
        XCTAssertEqual(coordinator.clients(in: .connected), [.claudeCode, .cursor, .copilot])
        XCTAssertEqual(coordinator.clients(in: .notFound), [.antigravity, .opencode])
        await coordinator.activate(.cursor)
        let before = coordinator.session(for: .cursor)
        XCTAssertTrue(AgentAccessPresentation(client: .cursor, session: before).showsConnectedGuide)
        let original = operations.look!
        coordinator.operations.look = { client in
            if client == .cursor { return .init(status: .notConnected, fingerprints: [nil]) }
            return await original(client)
        }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.clients(in: .connected), [.claudeCode, .cursor, .copilot])
        XCTAssertTrue(AgentAccessPresentation(client: .cursor, session: coordinator.session(for: .cursor)).showsConnectedGuide)
        coordinator.collapse()
        XCTAssertEqual(coordinator.clients(in: .notConnected), [.cursor, .grok])
    }

    func testDefinitiveCheckSurvivesSameFilesButNotAnEdit() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])]) }
        operations.check = { _, _ in throw AgentOnboardingFailure.entryOverridden }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.startCheck(.copilot)
        XCTAssertEqual(coordinator.group(for: .copilot), .needsAttention)
        coordinator.collapse()
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .copilot), .needsAttention)
        coordinator.operations.check = { _, _ in throw AgentOnboardingFailure.timedOut }
        await coordinator.startCheck(.copilot)
        coordinator.collapse()
        XCTAssertEqual(coordinator.group(for: .copilot), .needsAttention)
        coordinator.operations.look = { _ in .init(status: .connected, fingerprints: [Data([2])]) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .copilot), .connected)
        XCTAssertNil(coordinator.session(for: .copilot).attempt.failure)
        await coordinator.startCheck(.copilot)
        XCTAssertEqual(coordinator.group(for: .copilot), .connected)
        XCTAssertEqual(coordinator.session(for: .copilot).attempt.failure, .timedOut)
    }

    func testConnectAlreadyConnectedWinsUntilFilesChange() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .notConnected, fingerprints: [nil]) }
        operations.check = { client, _ in
            .init(outcome: .verifiedConnected, targetSummary: client.rawValue, plan: nil, failure: nil,
                  discovery: .configured)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.activate(.cursor)
        XCTAssertEqual(coordinator.expandedClient, .cursor)
        XCTAssertEqual(coordinator.group(for: .cursor), .connected)
        XCTAssertEqual(coordinator.session(for: .cursor).attempt.phase, .completed)
        coordinator.collapse()
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .cursor), .connected)
        coordinator.operations.look = { _ in .init(status: .needsAttention, fingerprints: [Data([1])]) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .cursor), .needsAttention)
    }

    func testUnverifiedWriteCannotLookLikeSuccessfulSetup() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .notConnected, fingerprints: [nil]) }
        operations.check = { client, _ in
            .init(outcome: .notConfigured, targetSummary: client.rawValue,
                  plan: AgentClientConnector().localPlan(for: client), failure: nil)
        }
        operations.authenticate = { .confirmed }
        operations.apply = { client, _, _ in
            .init(outcome: .configuredUnverified, changeStatus: .writtenUnverified,
                  failure: .claudeWriteTimedOut(.written), targetSummary: client.rawValue)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.activate(.claudeCode)
        coordinator.operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])]) }
        await coordinator.confirm(.claudeCode)
        coordinator.collapse()
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .claudeCode), .needsAttention)
        coordinator.operations.check = { client, _ in
            .init(outcome: .verifiedConnected, targetSummary: client.rawValue,
                  plan: nil, failure: nil, discovery: .configured)
        }
        await coordinator.startCheck(.claudeCode)
        XCTAssertEqual(coordinator.group(for: .claudeCode), .connected)
    }

    func testMissingNameStartsFullCheckAndFailureStaysInline() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .notFound) }
        operations.check = { _, _ in throw AgentOnboardingFailure.cliMissing }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.activate(.opencode)
        XCTAssertEqual(coordinator.expandedClient, .opencode)
        XCTAssertEqual(coordinator.session(for: .opencode).attempt.failure, .cliMissing)
        XCTAssertNil(coordinator.session(for: .opencode).plan)
        XCTAssertEqual(coordinator.group(for: .opencode), .notFound)
    }

    func testLookCannotDisplaceCheckConfirmationWriteOrRecovery() async {
        let checking = Gate()
        let writing = Gate()
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .notConnected) }
        operations.check = { client, _ in
            await checking.wait()
            return .init(outcome: .notConfigured, targetSummary: client.rawValue,
                         plan: AgentClientConnector().localPlan(for: client), failure: nil)
        }
        operations.authenticate = { .confirmed }
        operations.apply = { client, _, _ in
            await writing.wait()
            return .init(outcome: .notConfigured, changeStatus: .restoreFailed, failure: .restoreFailed,
                         targetSummary: client.rawValue)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        let check = Task { await coordinator.activate(.grok) }
        await checking.started()
        coordinator.operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])]) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.session(for: .grok).attempt.phase, .checking)
        XCTAssertEqual(coordinator.group(for: .grok), .notConnected)
        XCTAssertEqual(coordinator.group(for: .cursor), .connected)
        coordinator.operations.look = { _ in .init(status: .notConnected) }
        await checking.release()
        await check.value
        let confirmation = coordinator.session(for: .grok)
        XCTAssertEqual(confirmation.attempt.phase, .readyToConfirm)
        coordinator.operations.look = { _ in .init(status: .notFound) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.session(for: .grok), confirmation)
        let write = Task { await coordinator.confirm(.grok) }
        await writing.started()
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.session(for: .grok).attempt.phase, .applying)
        XCTAssertEqual(coordinator.group(for: .grok), .notConnected)
        await writing.release()
        await write.value
        coordinator.collapse()
        coordinator.operations.look = { _ in .init(status: .connected) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .grok), .needsAttention)
        await coordinator.activate(.grok)
        XCTAssertEqual(coordinator.session(for: .grok).attempt.phase, .recoveryRequired)
    }

    func testOneSlowLookDoesNotBlockOthersAndOlderPassCannotWin() async {
        let gate = Gate()
        var operations = AgentOnboardingOperations.inactive
        operations.look = { client in
            XCTAssertFalse(Thread.isMainThread)
            if client == .grok { await gate.wait() }
            return .init(status: .notFound)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        let older = coordinator.refreshSettings()
        await gate.started()
        for _ in 0..<100 where coordinator.clients(in: .notFound).count != 6 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(coordinator.clients(in: .notFound), AgentClient.allCases.filter { $0 != .grok })
        coordinator.operations.look = { _ in .init(status: .connected) }
        await coordinator.refreshSettings()?.value
        await gate.release()
        await older?.value
        XCTAssertEqual(coordinator.clients(in: .connected), AgentClient.allCases)
    }

    func testChangedFilesDiscardAResultEvenIfTheCheckSucceeded() async {
        let gate = Gate()
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])]) }
        operations.check = { client, _ in
            await gate.wait()
            return .init(outcome: .verifiedConnected, targetSummary: client.rawValue, plan: nil,
                         failure: nil, discovery: .configured)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        let check = Task { await coordinator.startCheck(.cursor) }
        await gate.started()
        coordinator.operations.look = { _ in .init(status: .notConnected, fingerprints: [nil]) }
        await gate.release()
        await check.value
        XCTAssertNil(coordinator.session(for: .cursor).checkedStatus)
        XCTAssertNil(coordinator.session(for: .cursor).lastKnownResult)
        XCTAssertEqual(coordinator.group(for: .cursor), .notConnected)
    }

    func testRepairStaysInAttentionAfterCancelUntilEdited() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])], backsUpSettings: true) }
        operations.check = { client, _ in
            var plan = AgentClientConnector().localPlan(for: client)
            plan.configurationPresent = true
            return .init(outcome: .configuredUnverified, targetSummary: client.rawValue, plan: plan,
                         failure: nil, discovery: .untrusted)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.startCheck(.codex)
        coordinator.disappear()
        XCTAssertEqual(coordinator.expandedClient, .codex)
        XCTAssertEqual(coordinator.group(for: .codex), .needsAttention)
        let view = AgentAccessPresentation(client: .codex, session: coordinator.session(for: .codex))
        XCTAssertEqual(view.headline, appLocalizedFormat(
            "Ask Key will repair its reminder in %@'s settings and back up the current ones.", "Codex"))
        coordinator.collapse()
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .codex), .needsAttention)
        coordinator.operations.look = { _ in .init(status: .connected, fingerprints: [Data([2])]) }
        await coordinator.refreshSettings()?.value
        XCTAssertEqual(coordinator.group(for: .codex), .connected)
    }

    func testInconclusiveFailureKeepsGuideAndLeavingClosesDetails() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .connected) }
        operations.check = { _, _ in throw AgentOnboardingFailure.timedOut }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.startCheck(.cursor)
        let view = AgentAccessPresentation(client: .cursor, session: coordinator.session(for: .cursor))
        XCTAssertTrue(view.showsConnectedGuide)
        XCTAssertEqual(view.accessibilityValue(expanded: true), appLocalizedFormat("%@, expanded", view.status.title))
        XCTAssertEqual(view.accessibilityValue(expanded: false), appLocalizedFormat("%@, collapsed", view.status.title))
        XCTAssertFalse(view.headline.contains("needs attention"))
        XCTAssertFalse(view.detail.isEmpty)
        coordinator.disappear()
        XCTAssertNil(coordinator.expandedClient)
    }

    func testCancelledSystemPromptReleasesPlanAndRefreshes() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .notConnected, fingerprints: [nil]) }
        operations.check = { client, _ in
            .init(outcome: .notConfigured, targetSummary: client.rawValue,
                  plan: AgentClientConnector().localPlan(for: client), failure: nil)
        }
        operations.authenticate = { .cancelled }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.refreshSettings()?.value
        await coordinator.activate(.cursor)
        coordinator.operations.look = { _ in .init(status: .connected, fingerprints: [Data([1])]) }
        await coordinator.confirm(.cursor)
        for _ in 0..<100 where coordinator.group(for: .cursor) != .connected {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(coordinator.session(for: .cursor).plan)
        XCTAssertNil(coordinator.expandedClient)
        XCTAssertEqual(coordinator.group(for: .cursor), .connected)
    }

    func testIncompleteReadClearsCheckedConnectionEvenWithSameFingerprint() async {
        var operations = AgentOnboardingOperations.inactive
        operations.look = { _ in .init(status: .connected, fingerprints: [nil]) }
        operations.check = { client, _ in
            .init(outcome: .verifiedConnected, targetSummary: client.rawValue, plan: nil, failure: nil,
                  discovery: .configured)
        }
        let coordinator = AgentOnboardingCoordinator(operations: operations)
        await coordinator.startCheck(.cursor)
        coordinator.disappear()
        coordinator.operations.look = { _ in .init(status: .needsAttention, fingerprints: [nil], complete: false) }
        await coordinator.refreshSettings()?.value
        let session = coordinator.session(for: .cursor)
        XCTAssertNil(session.checkedStatus)
        XCTAssertNil(session.lastKnownResult)
        XCTAssertEqual(coordinator.group(for: .cursor), .needsAttention)
    }

    func testRepairWithoutBackupUsesShortSentence() {
        var session = AgentClientOnboardingSession.idle
        session.attempt.phase = .readyToConfirm
        session.plan = AgentClientConnector().localPlan(for: .cursor)
        session.plan?.configurationPresent = true
        XCTAssertEqual(AgentAccessPresentation(client: .cursor, session: session).headline,
                       appLocalizedFormat("Ask Key will repair its reminder in %@'s settings.", "Cursor"))
    }

    private actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func started() async {
            for _ in 0..<200 where continuation == nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if continuation == nil { XCTFail("Operation did not start") }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }
}
