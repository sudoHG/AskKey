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
    /// caller's transaction, keeping the mapping and the rest of the record.
    func markSyncDeletions(_ db: Database, credentialIDs: [String]) throws {
        guard let tables = try syncTables(in: db) else { return }
        for id in credentialIDs {
            guard var record = try tables.itemRecord(credentialID: id), record.payload.deleted != true else { continue }
            record.payload.deleted = true
            try tables.save(record)
        }
    }

    /// A restore of a credential whose item holds a tombstone, in the restore's transaction:
    /// the credential moves to a new item, as a credential created here, and the old item keeps
    /// its tombstone and deletion marker without it. The new binding keeps the base, a `freeze`
    /// reason and a Hide intent; it publishes what a local create of that base publishes with
    /// Use Allow from other Macs off, the stricter mode, until the setting is applied again. A
    /// conflict still open on the deleted item, even a local-only one, refuses the restore.
    /// `proposed` takes the new binding's effective permission.
    func restoreSyncItem(_ db: Database, proposed: inout CredentialRecord) throws {
        guard let tables = try syncTables(in: db),
              var deleted = try tables.itemRecord(credentialID: proposed.id),
              try deleted.payload.holdsTombstone() else { return }
        guard let old = deleted.payload.permission else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        if old.hasOpenDecision { throw VaultError.credentialSyncDecisionPending }
        let created = SyncPermissionTable.initial(.local, own: old.base, allowRemote: false)
        let state = SyncPermissionState(base: created.base, synced: created.synced,
                                        reasons: old.contains(.freeze) ? [.freeze] : [], hasHideIntent: old.hasHideIntent)
        deleted.credentialID = nil
        deleted.payload.permission = nil
        try tables.save(deleted)
        try tables.save(SyncItemRecord(itemID: .random(), kind: .credential, credentialID: proposed.id,
                                       payload: SyncRecordPayload(permission: state)))
        proposed.permission = state.effective.rawValue
    }
}

extension SyncRecordPayload {
    /// Whether the item's applied version is a tombstone.
    func holdsTombstone() throws -> Bool {
        try applied?.version().contentFormat == SyncItemVersion.tombstoneFormat
    }
}

extension SyncTables {
    /// The credential items whose credential this Mac deleted for good while their current
    /// version is no tombstone: each owes one, which the sending path publishes.
    package func tombstonesOwed() throws -> [SyncID] {
        try itemRecords(kind: .credential).filter { record in
            try record.payload.deleted == true && !record.payload.holdsTombstone()
        }.map(\.itemID)
    }
}

extension Vault {
    /// The items whose purged or permanently deleted credential still owes a tombstone.
    package func syncTombstonesOwed() throws -> [SyncID] {
        try store.readSyncTables { try $0.tombstonesOwed() }
    }
}
