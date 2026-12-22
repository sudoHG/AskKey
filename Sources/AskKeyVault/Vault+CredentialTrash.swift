import CryptoKit
import Foundation
import AskKeyBroker
import AskKeyDevices

extension Vault {
    public func listRecycledTextCredentials() throws -> [ManagedTextCredential] {
        try requireManagementSession()
        let key = try requireKey()
        return try store.fetchRecycledCredentials()
            .map { try managedCredential(from: $0, key: key, includeSecrets: false) }
    }

    public func restoreRecycledTextCredential(
        id: String,
        expectedTag: CredentialRowTag,
        using authenticator: ManagementAuthenticator
    ) throws {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        _ = try requireKey()
        try performRecycledCredentialMutation(id: id, expectedTag: expectedTag) {
            try store.restoreCredential(id: id, capture: syncCapture())
        }
    }

    public func permanentlyDeleteRecycledTextCredential(
        id: String,
        expectedTag: CredentialRowTag,
        using authenticator: ManagementAuthenticator
    ) throws {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        _ = try requireKey()
        try performRecycledCredentialMutation(id: id, expectedTag: expectedTag) {
            try store.deleteRecycledCredential(id: id)
        }
    }

    /// The automatic purge of a workspace load. Returns the purged credential
    /// IDs, none on a member of a synced library (`purgeOrAskForFetch`).
    @discardableResult
    public func purgeRecycledTextCredentials(
        olderThan now: Date,
        using authenticator: ManagementAuthenticator
    ) throws -> [String] {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        _ = try requireKey()
        let removed = try purgeOrAskForFetch(at: now)
        if !removed.isEmpty { notifySnapshotRelevantChange() }
        return removed
    }

    /// The automatic purge at launch and every hour. Returns the purged credential
    /// IDs, none on a member of a synced library (`purgeOrAskForFetch`).
    @discardableResult
    public func purgeExpiredRecycledCredentials() throws -> [String] {
        try purgeUnderExclusiveChange(.management) { try purgeOrAskForFetch(at: currentDate) }
    }

    /// The automatic purge of a member, once a complete fetch has been applied:
    /// another Mac may have restored the credential meanwhile (credential-sync
    /// spec → Local storage → Purge). `permit` is that fetch's.
    @discardableResult
    package func purgeExpiredRecycledCredentials(afterFetchUnder permit: SyncPermit) throws -> [String] {
        try purgeUnderExclusiveChange(.background) {
            try permit.checked { try purge(at: currentDate, afterFetch: true) ?? [] }
        }
    }

    /// What fetches and then purges when an automatic purge is due on a member:
    /// the schedule of the running sync coordinator, which does nothing once it
    /// has stopped. It is called on the purge's thread, so it only starts the work.
    package func onSyncPurge(_ handler: @escaping @Sendable () -> Void) { deviceState.setPurgeHandler(handler) }

    /// A Mac that is no member of a synced library purges. A member asks its
    /// running coordinator to, and without one purges nothing.
    private func purgeOrAskForFetch(at now: Date) throws -> [String] {
        if let removed = try purge(at: now, afterFetch: false) { return removed }
        deviceState.askForPurge()
        return []
    }

    private func purge(at now: Date, afterFetch: Bool) throws -> [String]? {
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        return try store.purgeRecycledCredentials(
            deletedOnOrBefore: sharedDateFormatter.string(from: cutoff), afterFetch: afterFetch
        )
    }

    private func purgeUnderExclusiveChange(_ kind: AgentAccessGate.ChangeKind, _ purge: () throws -> [String]) throws -> [String] {
        let wasPaused = try agentAccessGate.beginExclusiveChange(kind)
        var changed = false
        defer { finishCredentialChange(wasPaused: wasPaused, snapshotChanged: changed) }
        let removed = try purge()
        changed = !removed.isEmpty
        return removed
    }

    private func performRecycledCredentialMutation(
        id: String,
        expectedTag: CredentialRowTag,
        _ mutation: () throws -> Void
    ) throws {
        let wasPaused = try agentAccessGate.beginExclusiveChange()
        var changed = false
        defer { finishCredentialChange(wasPaused: wasPaused, snapshotChanged: changed) }
        try requireLoadedRow(id: id, expectedTag: expectedTag)
        try mutation()
        brokerRequests.cancelPending(credentialID: id)
        approvalRequests.cancelPending(credentialID: id)
        changed = true
    }
}
