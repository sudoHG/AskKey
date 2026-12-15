import CryptoKit
import Foundation
import AskKeyBroker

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

    /// Returns the purged credential IDs.
    @discardableResult
    public func purgeRecycledTextCredentials(
        olderThan now: Date,
        using authenticator: ManagementAuthenticator
    ) throws -> [String] {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        _ = try requireKey()
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let removed = try store.purgeRecycledCredentials(
            deletedOnOrBefore: sharedDateFormatter.string(from: cutoff)
        )
        if !removed.isEmpty { notifySnapshotRelevantChange() }
        return removed
    }

    /// Returns the purged credential IDs.
    @discardableResult
    public func purgeExpiredRecycledCredentials() throws -> [String] {
        let wasPaused = try agentAccessGate.beginExclusiveChange()
        var changed = false
        defer { finishCredentialChange(wasPaused: wasPaused, snapshotChanged: changed) }
        let cutoff = currentDate.addingTimeInterval(-30 * 24 * 60 * 60)
        let removed = try store.purgeRecycledCredentials(
            deletedOnOrBefore: sharedDateFormatter.string(from: cutoff)
        )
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
