import AskKeyDevices
import Foundation
import GRDB

/// Discard (credential-sync spec → Holds: "publish this Mac's newest eligible version of the item, its waiting
/// send if any, with a covering vector; with none, a tombstone with a covering vector"). A collision's Discard
/// is the same choice and shares this one implementation (#462). The version is recorded as the item's intent
/// on the covering base, in the transaction that marks the held row decided; the build adds the fresh entry
/// after a complete fetch, as for every version.
extension VaultStore {
    /// Records the Discard of a held version of `record` on `base`: this Mac's waiting send if any, else `own`,
    /// its newest eligible content of the item, else a tombstone, which also sets the deletion marker. A version
    /// built here awaiting confirmation is part of the waiting send: it goes back to an intent, so the covering
    /// version replaces it and nothing waits on a send that can no longer be saved. A waiting send that changed
    /// only the permission or recycle state carries `own` as its content, never the held version's. Returns
    /// whether it records a tombstone.
    @discardableResult
    func publishDiscard(_ tables: SyncTables, record: inout SyncItemRecord, base: SyncVersionReference,
                        own: BackupSnapshot.Credential?) throws -> Bool {
        let state = record.payload.permission
        if var intent = try tables.takeWaitingSend(record) {
            intent.base = base
            if intent.action == .create { intent.action = .update }
            if intent.action != .delete, intent.revision == nil {
                if let own { intent.revision = try SyncObjectCoding.encode(own) } else { intent.action = .delete }
            }
            if intent.action == .delete {
                intent.revision = nil
                intent.permission = nil
                intent.recycledAt = nil
                record.payload.deleted = true
                try tables.save(record)
            }
            try tables.saveIntent(intent)
            return intent.action == .delete
        }
        if var object = own {
            object.permission = state?.publishing(object.permission) ?? object.permission
            try tables.saveIntent(SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                             credentialID: record.credentialID, base: base, action: .update,
                                             revision: try SyncObjectCoding.encode(object), permission: object.permission,
                                             recycledAt: object.deletedAt.map { sharedDateFormatter.string(from: $0) }))
            return false
        }
        record.payload.deleted = true
        try tables.save(record)
        try tables.saveIntent(SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                         credentialID: record.credentialID, base: base, action: .delete))
        return true
    }

    /// Moves the credential to the Recycle Bin with its local clock, as an applied tombstone does; a credential
    /// already in the bin keeps its time and clock. Returns whether its row changed.
    func recycleForDiscard(_ tables: SyncTables, credentialID id: String, now: Date) throws -> Bool {
        guard let current = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential),
              current.deletedAt == nil else { return false }
        var row = current
        row.deletedAt = sharedDateFormatter.string(from: now)
        try recycleClock(tables, &row, previous: current, now: now)
        try credentialForPersistence(row).update(tables.db)
        return true
    }
}

extension SyncTables {
    /// This Mac's unsent change of a credential item as one intent, taken out of the queue: its pending intent,
    /// with the content of a version it built made explicit, or, with no pending intent, that built version back
    /// as an intent on its own vector. The caller saves what it keeps. Nil when it has neither.
    func takeWaitingSend(_ record: SyncItemRecord) throws -> SyncIntent? {
        let pending = try pendingIntent(record.itemID)
        let built = try builtVersion(record.itemID)
        var intent = pending?.value
        if let built {
            let version = try built.value.version()
            var object: BackupSnapshot.Credential?
            if case .credential(let credential)? = try? SyncItemContent(version) { object = credential }
            if intent == nil {
                intent = SyncIntent(
                    itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                    credentialID: record.credentialID, base: SyncVersionReference(version),
                    action: object == nil ? .delete : .update, revision: try object.map(SyncObjectCoding.encode),
                    permission: object?.permission, recycledAt: object?.deletedAt.map { sharedDateFormatter.string(from: $0) },
                    resolves: version.resolves.isEmpty ? nil : version.resolves.map(\.rawValue))
            } else if intent?.action != .delete, intent?.revision == nil, let object {
                intent?.revision = try SyncObjectCoding.encode(object)
            }
            try deleteOutbound(sequence: built.sequence)
        }
        if let pending { try deleteOutbound(sequence: pending.sequence) }
        return intent
    }
}
