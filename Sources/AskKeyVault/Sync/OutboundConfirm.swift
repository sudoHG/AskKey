import AskKeyDevices
import Foundation
import GRDB

/// Confirming a version this Mac built (credential-sync spec → Sending; Heads: a version is confirmed
/// once CloudKit saved it, sent and confirmed or fetched). The confirmed version becomes the item's
/// applied version unless an applied arrival already superseded it; a restriction-only version moves
/// its intent's base to it. The synced permission becomes the confirmed one, which fulfils a Hide
/// intent once it carries Hidden with no decision open.
extension VaultStore {
    /// Confirms the item's built version with this digest in the caller's transaction; false when the
    /// item has none awaiting confirmation with it.
    func confirmSyncBuilt(_ db: Database, _ tables: SyncTables, itemID: SyncID, digest: SyncDigest,
                          wrapEpoch: UInt32, systemFields: Data?) throws -> Bool {
        guard let built = try tables.builtVersion(itemID), try built.value.version().digest == digest else { return false }
        let version = try built.value.version()
        try tables.deleteOutbound(sequence: built.sequence)
        guard var record = try tables.itemRecord(itemID) else { return true }
        if let applied = try record.payload.applied?.version(), version.vector.compare(applied.vector) != .dominates {
            return true
        }
        try record.apply(SyncInboundItem(version: version, wrapEpoch: wrapEpoch, systemFields: systemFields))
        try tables.save(record)
        if built.value.restrictionOnly, var intent = try tables.pendingIntent(itemID)?.value {
            intent.base = SyncVersionReference(version)
            try tables.saveIntent(intent)
        }
        if let id = record.credentialID, case .credential(let content)? = try? SyncItemContent(version) {
            _ = try updateSyncPermission(db, credentialID: id) { state in
                state.synced = content.permission
                state.fulfillHideIntent(confirmedCurrent: content.permission)
            }
        }
        return true
    }
}

extension SyncApplyTransaction {
    /// An applied version that dominates this Mac's version awaiting confirmation retires it in the
    /// same transaction: its writer built on it, so CloudKit held it, and it is never sent again.
    func retireSupersededBuilt() throws {
        guard let built = try tables.builtVersion(version.itemID),
              version.vector.compare(try built.value.version().vector) == .dominates else { return }
        try tables.deleteOutbound(sequence: built.sequence)
    }

    /// The fetched copy of this Mac's own version awaiting confirmation: CloudKit holds it.
    mutating func confirm(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        if let id = record.credentialID { try touch(id) }
        _ = try store.confirmSyncBuilt(db, tables, itemID: record.itemID, digest: version.digest,
                                       wrapEpoch: item.wrapEpoch, systemFields: item.systemFields)
        return .confirmed
    }
}

extension Vault {
    /// The send confirmed that CloudKit saved this Mac's version of the item, under `wrapEpoch` with
    /// these system fields. Returns false when no version with that digest awaits confirmation.
    @discardableResult
    package func confirmSyncVersion(itemID: SyncID, digest: SyncDigest, wrapEpoch: UInt32,
                                    systemFields: Data?) throws -> Bool {
        let store = try store
        return try store.writeSyncTables { tables in
            try store.confirmSyncBuilt(tables.db, tables, itemID: itemID, digest: digest, wrapEpoch: wrapEpoch,
                                       systemFields: systemFields)
        }
    }

    /// The pending intents, in queue order: the changes waiting to send.
    package func syncPendingIntents() throws -> [SyncIntent] {
        try store.readSyncTables { try $0.pendingIntents().map(\.value) }
    }

    /// The versions built here awaiting confirmation, in queue order.
    package func syncBuiltVersions() throws -> [SyncBuiltVersion] {
        try store.readSyncTables { try $0.builtVersions().map(\.value) }
    }
}
