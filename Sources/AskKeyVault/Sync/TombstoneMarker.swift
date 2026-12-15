import AskKeyDevices
import Foundation
import GRDB

/// Tombstones, the deletion marker and the purge's tombstone (credential-sync spec → Receiving
/// → Tombstones and recycling; Local storage). A remote tombstone moves the credential into the
/// Recycle Bin with its local clock and sets the marker, which stays when no copy is left; the
/// copy is purged 30 days after that clock. Deleting a bound credential for good here (Delete
/// Permanently, either purge) keeps the mapping and sets the marker in the same transaction, so
/// an item whose current version is no tombstone yet owes one: otherwise the recycled content
/// would return on every later join or restore. Restoring a credential whose item holds a
/// tombstone creates a new item. A library before 0004, and a credential bound to no item,
/// behave exactly as before.
extension VaultStore {
    /// Sets the deletion marker of the item bound to each credential deleted for good in the
    /// caller's transaction, keeping the mapping and the rest of the record. On a member the
    /// purge's tombstone is captured as a delete intent; an item never published, whose unbuilt
    /// create the delete cancels, leaves nothing to mark.
    func markSyncDeletions(_ db: Database, credentialIDs: [String]) throws {
        guard let tables = try syncTables(in: db) else { return }
        for id in credentialIDs {
            guard var record = try tables.itemRecord(credentialID: id) else { continue }
            if try captureSyncDeletion(tables, record) { continue }
            guard record.payload.deleted != true else { continue }
            record.payload.deleted = true
            try tables.save(record)
        }
    }

    /// A restore of a credential whose item holds a tombstone, in the restore's transaction:
    /// the credential moves to a new item, as a credential created here, and the old item keeps
    /// its tombstone and deletion marker without it. The new binding keeps the base, a `freeze`
    /// reason and a Hide intent, and publishes its create by the permission table with Use Allow
    /// from other Macs as `capture` read it; on a member its create intent is recorded. A
    /// conflict still open on the deleted item, even a local-only one, refuses the restore.
    /// `proposed` takes the new binding's effective permission.
    func restoreSyncItem(_ db: Database, proposed: inout CredentialRecord, capture: SyncCapture = .unread) throws {
        guard let tables = try syncTables(in: db),
              var deleted = try tables.itemRecord(credentialID: proposed.id),
              try deleted.payload.holdsTombstone() || tables.ownsUnsentDeletion(deleted) else { return }
        guard let old = deleted.payload.permission else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        if old.hasOpenDecision { throw VaultError.credentialSyncDecisionPending }
        let created = SyncPermissionTable.initial(.local, own: old.base, allowRemote: capture.allowRemote)
        let state = SyncPermissionState(base: created.base, synced: old.publishing(created.synced),
                                        reasons: old.contains(.freeze) ? [.freeze] : [], hasHideIntent: old.hasHideIntent)
        deleted.credentialID = nil
        deleted.payload.permission = nil
        try tables.save(deleted)
        let itemID = SyncID.random()
        try tables.save(SyncItemRecord(itemID: itemID, kind: .credential, credentialID: proposed.id,
                                       payload: SyncRecordPayload(permission: state)))
        proposed.permission = state.effective.rawValue
        if try tables.isBound() { try recordSyncCreate(tables, itemID: itemID, row: proposed, publishing: state.synced) }
    }
}

extension SyncRecordPayload {
    /// Whether the item's applied version is a tombstone.
    func holdsTombstone() throws -> Bool {
        try applied?.version().contentFormat == SyncItemVersion.tombstoneFormat
    }
}

extension SyncTables {
    /// Whether this Mac's own deletion of the item is still unsent: a pending delete, such as Accept the
    /// Deletion's resolution, or a tombstone built and awaiting confirmation (Astra R1-3, Fable R1-5). A restore
    /// then moves to a new item, as it does once the tombstone is current, and the deletion stays.
    func ownsUnsentDeletion(_ record: SyncItemRecord) throws -> Bool {
        if try pendingIntent(record.itemID)?.value.action == .delete { return true }
        return try builtVersion(record.itemID)?.value.version().contentFormat == SyncItemVersion.tombstoneFormat
    }

    /// The credential items whose credential this Mac deleted for good while their current
    /// version is no tombstone: each owes one, which its delete intent builds. An item created here
    /// and never published, whose create the delete cancelled, owes nothing.
    package func tombstonesOwed() throws -> [SyncID] {
        try itemRecords(kind: .credential).filter { record in
            guard record.payload.deleted == true, try !record.payload.holdsTombstone() else { return false }
            return try record.payload.applied != nil || builtVersion(record.itemID) != nil
                || pendingIntent(record.itemID)?.value.action == .delete
        }.map(\.itemID)
    }
}

extension Vault {
    /// The items whose purged or permanently deleted credential still owes a tombstone.
    package func syncTombstonesOwed() throws -> [SyncID] {
        try store.readSyncTables { try $0.tombstonesOwed() }
    }
}
