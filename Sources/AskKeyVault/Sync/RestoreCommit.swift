import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// A library whose whole content a restore brought here, and that is still in iCloud: this Mac offers to delete it once the
/// new one has everything.
package struct SyncRestoredLibrary: Codable, Equatable, Sendable {
    private let id: Data
    /// The names of the Macs that lose their sync with it.
    package let members: [String]

    package var libraryID: SyncID? { SyncID(rawValue: id) }

    init(_ preview: SyncRestorePreview) { (id, members) = (preview.libraryID.rawValue, preview.members) }
}

extension Vault {
    /// Puts what `preview` says in the place of every credential here, and begins to found the library `libraryID` from it as
    /// `founder` (credential-sync spec → Recovery key, rotation and restore). `inventory` is a new scan's, and `session` is that
    /// of the person's authentication.
    ///
    /// Read authentication and Use Allow from other Macs are written before the transaction that relies on them. It is one
    /// transaction under the exclusive management change, so a failure anywhere leaves every credential as it was, and read
    /// authentication on. After it, nothing that an agent asked for or was given counts any more.
    package func commitSyncRestore(_ preview: SyncRestorePreview, with inventory: SyncRestoreInventory, founding libraryID: SyncID,
                                   as founder: SyncStatement.Member, userRecordName: String, session: UInt64,
                                   under permit: SyncAccountPermit, renameSuffix: SyncRestoreSuffix) throws {
        let key = try requireKey()
        func requireSession() throws {
            guard managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
        }
        try requireSession()
        guard preview.credentials > 0 else { throw SyncRestoreError.nothingToRestore }
        guard inventory.library.digest == preview.digests.remote else { throw SyncMergeError.changed }
        try updateReadApprovalAuthentication(true)
        try saveSyncAllowRemote(true, libraryID: libraryID)

        let store = try store, now = currentDate
        let wasPaused = try agentAccessGate.beginExclusiveChange()
        var isReplaced = false
        defer { finishCredentialChange(wasPaused: wasPaused, snapshotChanged: isReplaced) }
        try permit.checked {
            try requireSession()
            try store.writeSyncTables { tables in
                try tables.requireNoLibrary()
                guard try tables.mergeLocalState(vaultKey: key).digest == preview.digests.local else { throw SyncMergeError.changed }
                let content = try SyncRestoreContent(inventory, tables, isCancellable: false)
                let plan = try SyncRestorePlan(content, writers: inventory.library.eligibility.state, isComplete: preview.isComplete,
                                               renameSuffix: renameSuffix)
                try tables.clearForRestore()
                for credential in plan.credentials {
                    try autoreleasepool {
                        guard case .credential(var object) = try SyncItemContent(inventory.library.item(credential.record, tables).version)
                        else { throw SyncMergeError.changed }
                        (object.name, object.groupName) = (credential.name, credential.group)
                        object.permission = credential.isHidden ? .hidden : .ask
                        var row = try syncAppliedRecord(object, key: key)
                        row.id = UUID().uuidString
                        try store.credentialForPersistence(row).insert(tables.db)
                        // In the Recycle Bin it has its 30 days from now on.
                        if row.deletedAt != nil { try tables.startRecycleClock(credentialID: row.id, at: now) }
                    }
                }
                try CredentialGroupsConfig.write(plan.groups, tables.db, vaultKey: key)
                try tables.delete(.inbound)
                _ = try tables.beginBinding(libraryID, userRecordName: userRecordName, founder: founder,
                                            restored: preview.isComplete ? SyncRestoredLibrary(preview) : nil)
            }
        }
        isReplaced = true
        quiesceAgentAccess()
        if (try? savedAgentAccessPolicyState())?.isPaused == false {
            brokerRequests.resume()
            approvalRequests.resume()
        }
    }

    /// The person keeps the library that a restore has brought here, or it is gone: it is not offered any more.
    package func endSyncRestoredLibraryOffer(_ libraryID: SyncID) throws {
        try writeSyncTables { tables in
            guard var binding = try tables.binding(), binding.restored?.libraryID == libraryID else { return }
            binding.restored = nil
            try tables.setState(.binding, binding.encoded())
        }
    }
}

private extension SyncTables {
    /// Deletes every credential, and all that sync keeps but this: Credentials to Change, because what a lost Mac could read is
    /// still exposed, with the names of the Macs; this Mac's counter, because its Keychain mark stays; and the stage, which the
    /// new credentials come from.
    func clearForRestore() throws {
        // Before the rows that the names there come from.
        try keepShownExposures()
        try CredentialRecord.deleteAll(db)
        for table in SyncTable.allCases where ![.state, .exposures, .inbound].contains(table) { try delete(table) }
        for key in SyncStateKey.allCases where ![.counter, .members].contains(key) { try deleteState(key) }
    }
}
