import AskKeyDevices
import Foundation
import GRDB

/// A choice's local effects and plan, in one transaction (credential-sync spec → Conflicts → Resolution plans;
/// Delete versus edit; Permissions, the table). The conflict closes here at once: its reason lifts, the
/// conflicting version leaves the original and the branch closes. A published conflict records the original's
/// resolution as its intent, on the pointwise maximum of both sides and naming both digests: this Mac's side
/// (Keep This Mac's, Keep Both), the other side's content unchanged (Keep the Other's), or a deletion (Keep the
/// Edit, Accept the Deletion), each carrying Hidden while a Hide intent is outstanding. Keep Both saves the other
/// version as a new item, and Keep the Edit the edit, created here; the plan orders the rest. A local-only
/// conflict, which no other Mac holds, ends here alone: the other side becomes the original's applied version,
/// and Keep This Mac's keeps the oversized change on it.
extension VaultStore {
    /// Returns the credentials whose row changed.
    func resolveSyncConflict(_ tables: SyncTables, _ sides: SyncConflictSides, choice: SyncResolutionChoice,
                             rows: SyncResolutionRows) throws -> [String] {
        guard var record = try tables.itemRecord(sides.record.itemID) else { throw SyncResolutionError.notOpen }
        let published = sides.resolves != nil
        record.payload.conflicts = try record.payload.conflicts?.filter { try $0.version().digest.rawValue != sides.source }
        if record.payload.conflicts?.isEmpty == true { record.payload.conflicts = nil }
        if let branchID = sides.branch, var branch = try tables.itemRecord(branchID) {
            branch.payload.closed = true
            try tables.retirePublications(ofClosed: &branch, keepingBuilt: true)
            if record.payload.ownBranch == branchID.rawValue { record.payload.ownBranch = nil }
        }
        if !published {
            try record.apply(SyncInboundItem(version: sides.otherVersion, wrapEpoch: sides.other.wrapEpoch,
                                             systemFields: sides.other.systemFields))
        }
        var changed: [String] = []
        let id = record.credentialID
        var state = record.payload.permission
        if let id, var updated = state {
            updated.remove(.conflict, source: sides.source)
            if choice == .keepTheOthers, let theirs = sides.theirs {
                updated.applyVersion(permission: theirs.permission, allowRemote: rows.allowRemote)
            }
            state = updated
            record.payload.permission = updated
            try tables.save(record)
            _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = updated }
            changed.append(id)
        }
        let mineOut = sides.mine.map { mine -> BackupSnapshot.Credential in
            var object = mine
            object.permission = state?.publishingOwn(mine.permission, allowRemote: rows.allowRemote) ?? mine.permission
            return object
        }
        let theirsOut = sides.theirs.map { theirs -> BackupSnapshot.Credential in
            var object = theirs
            object.permission = state?.publishing(theirs.permission) ?? theirs.permission
            return object
        }
        let resolves = sides.resolves?.map(\.rawValue).sorted { $0.lexicographicallyPrecedes($1) }
        let base = SyncVersionReference(digest: sides.otherVersion.digest, vector: try sides.mergedVector())

        /// The original's resolution, replacing any intent it had.
        func resolve(_ object: BackupSnapshot.Credential?, credentialID: String?) throws {
            try tables.saveIntent(SyncIntent(
                itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue, credentialID: credentialID,
                base: base, action: object == nil ? .delete : .update, revision: try object.map(SyncObjectCoding.encode),
                permission: object?.permission, recycledAt: object?.deletedAt.map { sharedDateFormatter.string(from: $0) },
                resolves: resolves))
        }
        /// A local-only conflict's other side is the original's applied version now: this Mac's unsent
        /// change is dropped, or kept on it.
        func dropOwnChange() throws {
            if let queued = try tables.pendingIntent(record.itemID) { try tables.deleteOutbound(sequence: queued.sequence) }
            if let built = try tables.builtVersion(record.itemID) { try tables.deleteOutbound(sequence: built.sequence) }
        }

        var newItem: SyncID?
        switch (choice, published) {
        case (.keepThisMacs, true), (.keepBoth, true):
            try resolve(mineOut, credentialID: id)
            if let id, let mine = sides.mine { try writeLimits(tables, id, of: mine, original: record, now: rows.now) }
            if choice == .keepBoth {
                newItem = try insertSyncCopy(tables, rows: rows, theirs: theirsOut, hidden: state?.hasHideIntent == true)
                if let copy = try newItem.flatMap({ try tables.itemRecord($0)?.credentialID }) { changed.append(copy) }
            }
        case (.keepThisMacs, false):
            if var intent = try tables.pendingIntent(record.itemID)?.value {
                intent.base = base
                try tables.saveIntent(intent)
            }
            if let id, let mine = sides.mine { try writeLimits(tables, id, of: mine, original: record, now: rows.now) }
        case (.keepTheOthers, _):
            if published { try resolve(theirsOut, credentialID: id) } else { try dropOwnChange() }
            if let id, let state, var row = rows.other {
                if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db),
                   holder.id != id {
                    throw VaultError.credentialNameConflict(sides.theirs?.name ?? "")
                }
                let previous = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential)
                row.id = id
                row.permission = state.effective.rawValue
                // Every decision still open on the original keeps its recycle and shorter expiry (Astra R2-1).
                let limits = try tables.foldingOpenDecisions(
                    of: record, into: SyncRowLimits(deletedAt: row.deletedAt, expiresAt: row.expiresAt), now: rows.now)
                row.deletedAt = limits.deletedAt
                row.expiresAt = limits.expiresAt
                try recycleClock(tables, &row, previous: previous, now: rows.now)
                try credentialForPersistence(row).update(tables.db)
            }
        case (.keepTheEdit, _):
            if published { try resolve(nil, credentialID: sides.mine == nil ? id : nil) } else { try dropOwnChange() }
            record.payload.deleted = true
            if let mine = mineOut, let id, let state {
                // This Mac's edit moves to a new item, as a restore of a deleted item does. Another decision on it still
                // refuses the move; another branch of the original, arrived or held, is decided on the original, which
                // keeps it (#464 Astra R1-3 = Fable R1-3).
                if state.hasOpenDecision(besides: try tables.branchDecisionSources(of: record)) {
                    throw VaultError.credentialSyncDecisionPending
                }
                let item = SyncID.random()
                record.credentialID = nil
                record.payload.permission = nil
                try tables.save(record)
                let moved = SyncPermissionState(base: state.base, synced: mine.permission,
                                                reasons: state.contains(.freeze) ? [.freeze] : [],
                                                hasHideIntent: state.hasHideIntent)
                try tables.save(SyncItemRecord(itemID: item, kind: .credential, credentialID: id,
                                               payload: SyncRecordPayload(permission: moved)))
                // The row takes the moved state's effective permission in the same transaction (#466 Fable R1-1 =
                // Astra R1-4).
                _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = moved }
                try writeLimits(tables, id, of: sides.mine ?? mine, original: nil, now: rows.now)
                if let row = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) {
                    try recordSyncCreate(tables, itemID: item, row: row, publishing: mine.permission)
                }
                newItem = item
            } else {
                newItem = try insertSyncCopy(tables, rows: rows, theirs: theirsOut, hidden: state?.hasHideIntent == true)
                if let copy = try newItem.flatMap({ try tables.itemRecord($0)?.credentialID }) { changed.append(copy) }
            }
        case (.acceptTheDeletion, _):
            if published { try resolve(nil, credentialID: id) } else { try dropOwnChange() }
            record.payload.deleted = true
            if let id, let current = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential),
               current.deletedAt == nil {
                var row = current
                row.deletedAt = sharedDateFormatter.string(from: rows.now)
                try recycleClock(tables, &row, previous: current, now: rows.now)
                try credentialForPersistence(row).update(tables.db)
            }
        case (.keepBoth, false):
            throw SyncResolutionError.choiceNotOffered
        }
        try tables.save(record)
        // A local-only Keep the Other's publishes nothing: the other side, which may be this Mac's confirmed Hidden
        // stand-in, is the current version now (#467 Astra R1-3 = Fable R1-5).
        if !published, choice == .keepTheOthers { try tables.fulfillHideIntentIfCurrent(record.itemID) }
        if published, sides.branch != nil || newItem != nil, let resolves {
            try tables.saveResolutionPlan(SyncResolutionPlan(originID: record.itemID.rawValue,
                                                             branchID: sides.branch?.rawValue, resolves: resolves,
                                                             newItemID: newItem?.rawValue, base: base))
        }
        return changed
    }

    /// The other version saved here as a new item, created here: its row under the name the choice gave it,
    /// with the base a remote version of its permission takes, and its create publishing that version's
    /// permission, or Hidden while the original's Hide intent is outstanding.
    private func insertSyncCopy(_ tables: SyncTables, rows: SyncResolutionRows, theirs: BackupSnapshot.Credential?,
                                hidden: Bool) throws -> SyncID? {
        guard var row = rows.other, let theirs else { return nil }
        guard try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchCount(tables.db) == 0 else {
            throw VaultError.credentialNameConflict(rows.otherName ?? theirs.name)
        }
        let item = SyncID.random()
        row.id = UUID().uuidString
        var state = SyncPermissionState(base: SyncPermissionTable.appliedBase(theirs.permission, allowRemote: rows.allowRemote),
                                        synced: theirs.permission)
        if hidden { state.choose(.hidden) }
        // A row a choice creates while frozen takes the freeze, read before it is bound (Fable R1-8).
        if try tables.boundRowsAreFrozen() { state.add(.freeze) }
        row.permission = state.effective.rawValue
        try recycleClock(tables, &row, previous: nil, now: rows.now)
        try credentialForPersistence(row).insert(tables.db)
        try tables.save(SyncItemRecord(itemID: item, kind: .credential, credentialID: row.id,
                                       payload: SyncRecordPayload(permission: state)))
        try recordSyncCreate(tables, itemID: item, row: row, publishing: theirs.permission)
        return item
    }

    /// The row takes this side's recycle state and expiry, with every decision still open on `original` folded
    /// in (Astra R2-1), and the local recycle clock.
    func writeLimits(_ tables: SyncTables, _ id: String, of side: BackupSnapshot.Credential, original: SyncItemRecord?,
                     now: Date) throws {
        guard let current = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) else { return }
        var row = current
        var limits = SyncRowLimits(deletedAt: side.deletedAt.map { sharedDateFormatter.string(from: $0) },
                                   expiresAt: side.expiresAt.map { sharedDateFormatter.string(from: $0) })
        if let original { limits = try tables.foldingOpenDecisions(of: original, into: limits, now: now) }
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try recycleClock(tables, &row, previous: current, now: now)
        guard row.deletedAt != current.deletedAt || row.expiresAt != current.expiresAt else { return }
        try credentialForPersistence(row).update(tables.db)
    }

    /// The local recycle clock (credential-sync spec → Local storage): a recycle starts it now, a credential
    /// already in the bin keeps its time and clock, and a restore ends it.
    func recycleClock(_ tables: SyncTables, _ row: inout CredentialRecord, previous: CredentialRecord?,
                      now: Date) throws {
        switch (previous?.deletedAt, row.deletedAt) {
        case (nil, nil): break
        case (nil, .some): try tables.startRecycleClock(credentialID: row.id, at: now)
        case (.some(let kept), .some):
            row.deletedAt = kept
            try tables.keepRecycleClock(credentialID: row.id, deletedAt: kept)
        case (.some, nil): try tables.deleteRecycleClocks(credentialIDs: [row.id])
        }
    }
}
