import AskKeyBroker
import Foundation
import XCTest
@testable import AskKeyVault

/// The access gate's background exclusive change (credential-sync spec →
/// Receiving → Background gate): an agent operation that starts during one
/// waits for it, up to a bound, instead of failing with `agent_access_paused`.
final class SyncBackgroundGateTests: XCTestCase {
    private func activeGate(wait: TimeInterval) throws -> AgentAccessGate {
        let gate = AgentAccessGate(backgroundWait: wait)
        _ = try gate.beginExclusiveChange()
        gate.endExclusiveChange(paused: false)
        return gate
    }

    func testTheVaultWaitsTenSeconds() {
        XCTAssertEqual(AgentAccessGate().backgroundWait, 10)
    }

    func testAnAgentOperationStartingDuringABackgroundChangeWaitsForItsEnd() throws {
        let gate = try activeGate(wait: 5)
        XCTAssertFalse(try gate.beginExclusiveChange(.background))
        XCTAssertFalse(try gate.isPaused(), "a background change does not show agent access as paused")
        let operation = Concurrent { try gate.beginAgentOperation() }
        XCTAssertFalse(operation.finished(within: 0.3), "held, not refused")
        gate.endExclusiveChange(paused: false)
        XCTAssertTrue(operation.finished(within: 5))
        XCTAssertNoThrow(try operation.get())
        gate.endAgentOperation()
        XCTAssertFalse(try gate.isPaused())
    }

    func testAnAgentOperationHeldPastTheBoundFailsWithRequestRejected() throws {
        let gate = try activeGate(wait: 0.2)
        _ = try gate.beginExclusiveChange(.background)
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.2)
        gate.endExclusiveChange(paused: false)
        XCTAssertNoThrow(try gate.beginAgentOperation())
        gate.endAgentOperation()
    }

    func testAManagementChangeStillRefusesAgentOperationsAtOnce() throws {
        let gate = try activeGate(wait: 5)
        _ = try gate.beginExclusiveChange()
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            guard case VaultError.agentAccessPaused = $0 else { return XCTFail("expected a pause, got \($0)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(try gate.isPaused())
        gate.endExclusiveChange(paused: false)
    }

    func testABackgroundChangeNeverLiftsOrHidesAPause() throws {
        let gate = AgentAccessGate(backgroundWait: 5)
        XCTAssertTrue(try gate.isPaused())
        let wasPaused = try gate.beginExclusiveChange(.background)
        XCTAssertTrue(wasPaused)
        XCTAssertTrue(try gate.isPaused())
        let start = Date()
        XCTAssertThrowsError(try gate.beginAgentOperation()) {
            guard case VaultError.agentAccessPaused = $0 else { return XCTFail("expected a pause, got \($0)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "a paused gate does not hold the operation")
        gate.endExclusiveChange(paused: wasPaused)
        XCTAssertTrue(try gate.isPaused())
    }

    func testABackgroundChangeWaitsForRunningAgentOperations() throws {
        let gate = try activeGate(wait: 5)
        try gate.beginAgentOperation()
        let change = Concurrent { try gate.beginExclusiveChange(.background) }
        XCTAssertFalse(change.finished(within: 0.3))
        gate.endAgentOperation()
        XCTAssertTrue(change.finished(within: 5))
        XCTAssertEqual(try change.get(), false)
        gate.endExclusiveChange(paused: false)
    }

    func testAnAgentWriteWaitsForABackgroundChangeUpToTheBound() throws {
        let gate = try activeGate(wait: 5)
        _ = try gate.beginExclusiveChange(.background)
        let write = Concurrent { try gate.beginExclusiveAgentChange() }
        XCTAssertFalse(write.finished(within: 0.3))
        gate.endExclusiveChange(paused: false)
        XCTAssertTrue(write.finished(within: 5))
        XCTAssertEqual(try write.get(), false)
        gate.endExclusiveChange(paused: false)

        let bounded = try activeGate(wait: 0.2)
        _ = try bounded.beginExclusiveChange(.background)
        XCTAssertThrowsError(try bounded.beginExclusiveAgentChange()) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        bounded.endExclusiveChange(paused: false)
    }

    func testSpawnAuthorizationStillRejectsDuringABackgroundChange() throws {
        let gate = try activeGate(wait: 5)
        _ = try gate.beginExclusiveChange(.background)
        let start = Date()
        XCTAssertThrowsError(try gate.beginSpawnAuthorization()) {
            XCTAssertEqual($0 as? BrokerProviderError, .requestRejected)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "a prepared run is stopped, not held")
        gate.endExclusiveChange(paused: false)
    }

    /// Through the Vault: a background change writes one credential, revalidates
    /// it, and a catalog read that starts meanwhile waits and sees the result.
    func testAVaultBackgroundChangeHoldsTheCatalogUntilItCommits() throws {
        let library = try AgentAccessPolicyLibrary()
        defer { try? library.close() }
        let vault = library.vault
        try vault.beginManagementSession(using: .allow)
        try vault.resumeAgentAccess(using: .allow)
        let credential = try vault.createTextCredential(
            .init(name: "Synthetic Remote", value: "synthetic-value", permission: .allowed), using: .allow)
        XCTAssertEqual(try vault.brokerCredentialCatalog().map(\.name), ["Synthetic Remote"])

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let apply = Concurrent {
            try vault.performCredentialMutation(id: credential.id, gate: .background,
                                                expectedTag: credential.rowTag) {
                entered.signal()
                release.wait()
                var record = try XCTUnwrap(try vault.store.fetchCredential(id: credential.id))
                record.permission = CredentialPermission.hidden.rawValue
                try vault.store.updateCredential(record)
            }
        }
        entered.wait()
        XCTAssertFalse(try vault.isAgentAccessPaused())
        let catalog = Concurrent { try vault.brokerCredentialCatalog().map(\.name) }
        XCTAssertFalse(catalog.finished(within: 0.3))
        release.signal()
        XCTAssertTrue(apply.finished(within: 10))
        XCTAssertTrue(catalog.finished(within: 10))
        XCTAssertNoThrow(try apply.get())
        XCTAssertEqual(try catalog.get(), [], "the read ran after the change committed")
        XCTAssertFalse(try vault.isAgentAccessPaused())
    }

    func testAVaultBackgroundChangeIsBoundToTheRowItRead() throws {
        let library = try AgentAccessPolicyLibrary()
        defer { try? library.close() }
        let vault = library.vault
        try vault.beginManagementSession(using: .allow)
        try vault.resumeAgentAccess(using: .allow)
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

/// Runs `body` on another thread; `finished(within:)` says whether it returned.
private final class Concurrent<T>: @unchecked Sendable {
    private let group = DispatchGroup()
    private var result: Result<T, Error>?

    init(_ body: @escaping () throws -> T) {
        group.enter()
        DispatchQueue.global().async {
            self.result = Result { try body() }
            self.group.leave()
        }
    }

    func finished(within seconds: TimeInterval) -> Bool {
        group.wait(timeout: .now() + seconds) == .success
    }

    func get() throws -> T {
        try XCTUnwrap(result).get()
    }
}
