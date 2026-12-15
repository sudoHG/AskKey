import Foundation
import AskKeyBroker

extension Vault {
    /// Changes one credential row under the access gate's exclusive change of
    /// `gate`. The row must still carry `expectedTag`, the tag the caller's view
    /// loaded, or nothing is written and the change fails with `credentialChanged`
    /// (credential-sync spec → Permissions). Pending requests, approvals and
    /// delivered files for the credential end with the change. The row write in
    /// `mutation` applies the sync local-change rules in its own transaction
    /// (`VaultStore.applyLocalSyncChange`): a credential bound to a sync item
    /// stores its effective permission and takes only Hide while a hold, conflict
    /// or collision is open.
    func performCredentialMutation<T>(
        id: String,
        gate: AgentAccessGate.ChangeKind,
        expectedTag: CredentialRowTag,
        _ mutation: () throws -> T
    ) throws -> T {
        let deliveryManager = try fileDeliveryManager.get()
        let wasPaused = try agentAccessGate.beginExclusiveChange(gate)
        var changed = false
        defer { finishCredentialChange(wasPaused: wasPaused, snapshotChanged: changed) }
        try requireLoadedRow(id: id, expectedTag: expectedTag)
        let result = try mutation()
        brokerRequests.cancelPending(credentialID: id)
        approvalRequests.cancelPending(credentialID: id)
        deliveryManager.revoke(credentialID: id)
        changed = true
        return result
    }

    /// Called inside the exclusive change, before the write reads the row.
    func requireLoadedRow(id: String, expectedTag: CredentialRowTag) throws {
        guard let stored = try store.credentialRowTag(id: id) else {
            throw VaultError.credentialNotFound(id)
        }
        guard !expectedTag.bytes.isEmpty, stored == expectedTag else {
            throw VaultError.credentialChanged
        }
    }

    /// The first credential may be created without the management session only
    /// in an empty library on a Mac in no synced library. On a member Mac,
    /// creation always needs the session; a binding that cannot be read counts
    /// as one (credential-sync spec → Permissions).
    func mayCreateWithoutManagementSession() throws -> Bool {
        guard try store.fetchAllCredentials().isEmpty,
              try store.fetchRecycledCredentials().isEmpty else { return false }
        let store = try store
        let bound = try? store.db.read { try store.syncTables(in: $0)?.state(.binding) != nil }
        return bound == false
    }
}
