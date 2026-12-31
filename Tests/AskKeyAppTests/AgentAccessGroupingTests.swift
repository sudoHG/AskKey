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
