import AskKeyBroker
import Foundation
import XCTest
@testable import AskKeyVault

/// The access gate's background exclusive change (credential-sync spec →
/// Receiving → Background gate): an agent operation that starts during one
/// waits for it, up to a bound, instead of failing with `agent_access_paused`.
/// Every wait is bounded and every change is ended, so no test can hang.
final class SyncBackgroundGateTests: XCTestCase {
    private func activeGate(wait: TimeInterval) throws -> AgentAccessGate {
        let gate = AgentAccessGate(backgroundWait: wait)
        _ = try gate.beginExclusiveChange()
        gate.endExclusiveChange(paused: false)
        return gate
    }

    /// Begins a background change and ends it at the latest when the test does.
    private func backgroundChange(on gate: AgentAccessGate, paused: Bool = false) throws -> () -> Void {
        let wasPaused = try gate.beginExclusiveChange(.background)
        XCTAssertEqual(wasPaused, paused)
        var ended = false
        let end = { if !ended { ended = true; gate.endExclusiveChange(paused: wasPaused) } }
        addTeardownBlock(end)
        return end
    }

    func testTheVaultWaitsTenSeconds() {
        XCTAssertEqual(AgentAccessGate().backgroundWait, 10)
    }

    func testAnAgentOperationStartingDuringABackgroundChangeWaitsForItsEnd() throws {
        let gate = try activeGate(wait: 5)
        let endChange = try backgroundChange(on: gate)
        XCTAssertFalse(try gate.isPaused(), "a background change does not show agent access as paused")
        let operation = ConcurrentWork { try gate.beginAgentOperation() }
        XCTAssertTrue(operation.started())
        XCTAssertFalse(operation.finished(within: 0.3), "held, not refused")
        endChange()
        XCTAssertNoThrow(try operation.get(within: 5))
        gate.endAgentOperation()
        XCTAssertFalse(try gate.isPaused())
    }

    func testAnAgentOperationHeldPastTheBoundFailsWithRequestRejected() throws {
        let gate = try activeGate(wait: 0.2)
        let endChange = try backgroundChange(on: gate)
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.2)
        endChange()
        XCTAssertNoThrow(try gate.beginAgentOperation())
        gate.endAgentOperation()
    }

    func testAManagementChangeStillRefusesAgentOperationsAtOnce() throws {
        let gate = try activeGate(wait: 5)
        _ = try gate.beginExclusiveChange()
        defer { gate.endExclusiveChange(paused: false) }
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            guard case VaultError.agentAccessPaused = $0 else { return XCTFail("expected a pause, got \($0)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(try gate.isPaused())
    }

    func testABackgroundChangeNeverLiftsOrHidesAPause() throws {
        let gate = AgentAccessGate(backgroundWait: 5)
        XCTAssertTrue(try gate.isPaused())
        let endChange = try backgroundChange(on: gate, paused: true)
        XCTAssertTrue(try gate.isPaused())
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            guard case VaultError.agentAccessPaused = $0 else { return XCTFail("expected a pause, got \($0)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "a paused gate does not hold the operation")
        endChange()
        XCTAssertTrue(try gate.isPaused())
    }

    func testABackgroundChangeWaitsForRunningAgentOperations() throws {
        let gate = try activeGate(wait: 5)
        try gate.beginAgentOperation()
        var operationEnded = false
        defer { if !operationEnded { gate.endAgentOperation() } }
        let change = ConcurrentWork { try gate.beginExclusiveChange(.background) }
        XCTAssertTrue(change.started())
        XCTAssertFalse(change.finished(within: 0.3))
        gate.endAgentOperation()
        operationEnded = true
        XCTAssertEqual(try change.get(within: 5), false)
        gate.endExclusiveChange(paused: false)
    }

    func testAnAgentWriteWaitsForABackgroundChangeUpToTheBound() throws {
        let gate = try activeGate(wait: 5)
        let endChange = try backgroundChange(on: gate)
        let write = ConcurrentWork { () throws -> Bool in
            let paused = try gate.beginExclusiveAgentChange()
            gate.endExclusiveChange(paused: paused)
            return paused
        }
        XCTAssertTrue(write.started())
        XCTAssertFalse(write.finished(within: 0.3))
        endChange()
        XCTAssertEqual(try write.get(within: 5), false)
    }

    func testAnAgentWriteHeldPastItsDeadlineNeverStartsItsCommit() throws {
        let gate = try activeGate(wait: 0.2)
        let endChange = try backgroundChange(on: gate)
        let write = ConcurrentWork { () throws -> Bool in
            let paused = try gate.beginExclusiveAgentChange()
            gate.endExclusiveChange(paused: paused)
            return paused
        }
        XCTAssertTrue(write.started())
        XCTAssertThrowsError(try write.get(within: 5)) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        endChange()
        // The refused write holds nothing: the next change starts at once.
        let next = ConcurrentWork { try gate.beginExclusiveChange() }
        XCTAssertEqual(try next.get(within: 1), false)
        gate.endExclusiveChange(paused: false)
    }

    func testSpawnAuthorizationStillRejectsDuringABackgroundChange() throws {
        let gate = try activeGate(wait: 5)
        _ = try backgroundChange(on: gate)
        let start = Date()
        XCTAssertThrowsError(try gate.beginSpawnAuthorization()) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "a prepared run is stopped, not held")
    }

    // MARK: - Through the Vault

    private func activeVault() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        addTeardownBlock { try? library.close() }
        try library.vault.beginManagementSession(using: .allow)
        try library.vault.resumeAgentAccess(using: .allow)
        return library
    }

    /// Hides `id` from agents under a background change that runs `body` first.
    private func hideInBackground(_ vault: Vault, _ credential: ManagedTextCredential,
                                  before body: @escaping () -> Void) -> ConcurrentWork<Void> {
        ConcurrentWork {
            try vault.performCredentialMutation(id: credential.id, gate: .background,
                                                expectedTag: credential.rowTag) {
                body()
                var record = try XCTUnwrap(try vault.store.fetchCredential(id: credential.id))
                record.permission = CredentialPermission.hidden.rawValue
                try vault.store.updateCredential(record)
            }
        }
    }

    /// A background change writes one credential, and a catalog read that starts
    /// meanwhile waits and sees the result.
    func testAVaultBackgroundChangeHoldsTheCatalogUntilItCommits() throws {
        let vault = try activeVault().vault
        let credential = try vault.createTextCredential(
            .init(name: "Synthetic Remote", value: "synthetic-value", permission: .allowed), using: .allow)
        XCTAssertEqual(try vault.brokerCredentialCatalog().map(\.name), ["Synthetic Remote"])

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let apply = hideInBackground(vault, credential) {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(try vault.isAgentAccessPaused())
        let catalog = ConcurrentWork { try vault.brokerCredentialCatalog().map(\.name) }
        XCTAssertTrue(catalog.started())
        XCTAssertFalse(catalog.finished(within: 0.3))
        release.signal()
        XCTAssertNoThrow(try apply.get(within: 5))
        XCTAssertEqual(try catalog.get(within: 5), [], "the read ran after the change committed")
        XCTAssertFalse(try vault.isAgentAccessPaused())
    }

    /// A write request already holds its agent operation when it checks the
    /// catalog for a name conflict. A background change waiting for that
    /// operation must not hold the nested read, or both stall.
    func testAWriteRequestsNestedCatalogReadDoesNotWaitForAPendingBackgroundChange() throws {
        let vault = try activeVault().vault
        let target = try vault.createTextCredential(
            .init(name: "Synthetic Remote", value: "synthetic-value", permission: .allowed), using: .allow)
        let entered = DispatchSemaphore(value: 0)
        var request: ConcurrentWork<AgentTextWriteRequestOutcome>?
        var apply: ConcurrentWork<Void>?
        // The registry lock stops the request after it took its operation and
        // before its catalog read.
        vault.agentTextWrites.synchronized {
            request = ConcurrentWork {
                try vault.requestAgentTextWrite(.init(
                    operationID: "synthetic-nested", action: .create(name: "Synthetic New", value: "synthetic-new")))
            }
            XCTAssertTrue(request?.started() ?? false)
            Thread.sleep(forTimeInterval: 0.2)
            apply = hideInBackground(vault, target) { entered.signal() }
            XCTAssertTrue(apply?.started() ?? false)
            XCTAssertEqual(entered.wait(timeout: .now() + 0.3), .timedOut,
                           "the change waits for the request's operation")
        }
        let start = Date()
        let outcome = try XCTUnwrap(request).get(within: 5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the nested read did not wait for the change")
        guard case .submitted = outcome else { return XCTFail("expected a submitted request, got \(outcome)") }
        XCTAssertNoThrow(try XCTUnwrap(apply).get(within: 5))
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
    }

    func testAVaultBackgroundChangeIsBoundToTheRowItRead() throws {
        let vault = try activeVault().vault
        let loaded = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic-value"), using: .allow)
        try vault.updateCredentialPermission(id: loaded.id, expectedTag: loaded.rowTag, permission: .hidden,
                                             using: .allow)
        XCTAssertThrowsError(try vault.performCredentialMutation(
            id: loaded.id, gate: .background, expectedTag: loaded.rowTag) { XCTFail("must not run") }) {
            guard case VaultError.credentialChanged = $0 else { return XCTFail("expected credentialChanged, got \($0)") }
        }
        XCTAssertFalse(try vault.isAgentAccessPaused(), "a refused change leaves access as it was")
    }
}
