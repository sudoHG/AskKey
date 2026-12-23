import AskKeyDevices
import Foundation
import GRDB

/// Step 6 for a version that dominates this Mac's newest version of its record: the
/// restrictions, then the version rule (credential-sync spec → Receiving; Permissions).
extension SyncApplyTransaction {
    mutating func dominate(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        if environment.frozen {
            // Its restrictions apply alone while the freeze holds its content.
            if let id = record?.credentialID { try restrictDominating(id) }
            return .restricted
        }
        switch arrival.content {
        case .credential(let content): return try applyCredential(content, record: record)
        case .tombstone: return try applyDeletion(record)
        // Groups have their own route, and a newer format is held before this.
        case .group, .newer: throw SyncContentError.invalid
        }
    }

    /// The version rule: the credential row becomes the version's content, with the base the
    /// permission table gives, the recycle state with its local clock, and the effective
    /// permission. The record keeps the version, the replaced one as its fallback when another
    /// admission wrote it, and the state; what the version decides closes, collisions it
    /// supersedes included, and the deletion marker clears. Conflicts and collisions it leaves
    /// open keep their recycle and shorter expiry in the row. A row created here takes the
    /// undecided holds already stored for its item, a branch's included.
    private mutating func applyCredential(_ content: BackupSnapshot.Credential,
                                          record: SyncItemRecord?) throws -> SyncApplyOutcome {
        guard var row = arrival.record else { throw SyncContentError.invalid }
        var record = record ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let id = record.credentialID ?? UUID().uuidString
        // Name ownership (step 5): the name index covers recycled credentials.
        if arrival.lostName { return try collide(record) }
        if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(db), holder.id != id {
            return try collide(record)
        }
        var state: SyncPermissionState
        if record.credentialID != nil {
            guard let stored = record.payload.permission else {
                throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
            }
            state = stored
        } else {
            state = SyncPermissionTable.initial(.arrival(remote: content.permission), own: content.permission,
                                                allowRemote: environment.allowRemote)
        }
        let previous = try currentRow(id)
        try touch(id, previous == nil ? [] : .updated)
        state.applyVersion(permission: content.permission, allowRemote: environment.allowRemote)
        for source in try tables.closeDecided(&record, by: version) { state.remove(.conflict, source: source) }
        for source in try closeCollisions(of: record.itemID, liftingReasons: false, where: version.supersedes) {
            state.remove(.collision, source: source)
        }
        if previous == nil {
            try tables.attachOpenDecisions(of: version.itemID, to: &state)
            // The freeze that ends with this pass still stands: the thaw lifts it from this row with the others.
            if try tables.freezesNewRows() { state.add(.freeze) }
        }
        // A branch a cleanup closed before what decides it applied here leaves the intent to that version (#467 Fable
        // R1-1): a conflicting side offered again after the cleanup never fulfils it.
        if !record.awaitsResolution(after: version, seen: version.vector) {
            state.fulfillHideIntent(confirmedCurrent: content.permission)
        }
        row.id = id
        // Same-named groups are one group, in the spelling this Mac already uses.
        if let group = content.groupName, let spelling = try existingGroupSpelling(group, excluding: id), spelling != group {
            row.encryptedGroupName = try VaultCrypto.encrypt(spelling, using: try store.requireCredentialAuthenticationKey())
        }
        row.permission = state.effective.rawValue
        let limits = try foldingOpenConflicts(of: record, into: arrival.content.limits(now: environment.now))
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try applyRecycleState(&row, previous: previous)
        if previous == nil {
            try store.credentialForPersistence(row).insert(db)
        } else {
            try store.credentialForPersistence(row).update(db)
        }
        record.credentialID = id
        record.payload.permission = state
        record.payload.deleted = nil
        try record.apply(item)
        try tables.save(record)
        return .applied
    }

    /// A tombstone that dominates: the record keeps the deletion as its applied version and the
    /// deletion marker, even with no copy here, and the credential, if this Mac has it, moves to
    /// the Recycle Bin with its local clock (credential-sync spec → Tombstones and recycling).
    /// What it closes leaves the row: the recycle state and expiry are then those of the content
    /// the row keeps, the deletion and every decision still open, keeping the recycle clock.
    private mutating func applyDeletion(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        var record = record ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let replaced = record.payload.applied
        let lifted = try tables.closeDecided(&record, by: version)
        let collisions = try closeCollisions(of: record.itemID, liftingReasons: false, where: version.supersedes)
        try record.apply(item)
        record.payload.deleted = true
        try tables.save(record)
        guard let id = record.credentialID else { return .applied }
        try touch(id, .deleted)
        try updatePermission(id) { state in
            lifted.forEach { state.remove(.conflict, source: $0) }
            collisions.forEach { state.remove(.collision, source: $0) }
        }
        if lifted.isEmpty, collisions.isEmpty {
            try restrictRow(id)
        } else if let current = try currentRow(id) {
            var kept = SyncRowLimits(deletedAt: current.deletedAt, expiresAt: current.expiresAt)
            if let replaced, case .credential = try storedContent(replaced) {
                kept = try storedContent(replaced).limits(now: environment.now)
            }
            try writeLimits(id, try foldingOpenConflicts(of: record, into: kept)
                .folding(arrival.content.limits(now: environment.now)))
        }
        return .applied
    }

    /// A dominating version of a credential this Mac deleted for good. Its content is dropped, and the applied version
    /// and the deletion marker stay, but what it decides closes as when it applies: a choice here for a conflict it
    /// settled would reopen it (#477 Neon R1-4). A freeze keeps it staged and closes nothing (#477 Fable R1-1). Its
    /// writer built on this Mac's deletion if that is still unconfirmed, so CloudKit has had it: it is confirmed first,
    /// and neither sent again nor owed any more.
    mutating func dropDeletedHere(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        if environment.frozen { return .restricted }
        if let mine = try tables.builtVersion(version.itemID)?.value {
            _ = try store.confirmSyncBuilt(db, tables, itemID: version.itemID, digest: try mine.version().digest, wrapEpoch: mine.epoch,
                                           systemFields: nil)
        }
        var record = try tables.itemRecord(version.itemID) ?? record
        let lifted = try tables.closeDecided(&record, by: version)
        try tables.save(record)
        if let id = record.credentialID, !lifted.isEmpty {
            try updatePermission(id) { state in lifted.forEach { state.remove(.conflict, source: $0) } }
        }
        return .deletedHere
    }

    /// A dominating version's restrictions alone, while its content waits: the base lowers by
    /// the permission table (Hidden hides; with the setting off an Allow lowers nothing below
    /// Ask every time), the credential is recycled, and a shorter expiry applies.
    mutating func restrictDominating(_ id: String) throws {
        if let permission = arrival.content.permission {
            let allowRemote = environment.allowRemote
            try noteRestriction()
            try updatePermission(id) { $0.applyRestriction(permission: permission, allowRemote: allowRemote) }
        }
        try restrictRow(id)
    }

    /// Adds the arrival to the versions whose restriction applied alone (`SyncRecordPayload.restrictedBy`). A merge
    /// over the vector's limit leaves none, so no confirmation ends the restriction.
    private func noteRestriction() throws {
        guard var record = try tables.itemRecord(version.itemID) else { return }
        var restricting: SyncVersionReference? = SyncVersionReference(version)
        if record.payload.permission?.restricted != nil {
            let earlier = try record.payload.restrictedBy?.vector()
            restricting = earlier.flatMap { try? version.vector.merged(with: $0) }
                .map { SyncVersionReference(digest: version.digest, vector: $0) }
        }
        guard restricting != record.payload.restrictedBy else { return }
        record.payload.restrictedBy = restricting
        try tables.save(record)
    }
}

extension SyncItemVersion {
    /// Whether this version supersedes a held collision of its item: it dominates it, or it is
    /// that version applying now.
    func supersedes(_ held: SyncItemVersion) -> Bool {
        held.digest == digest || vector.compare(held.vector) == .dominates
    }
}

extension SyncVersionVector {
    /// Whether what has this vector took in everything that `other` names.
    func covers(_ other: SyncVersionVector) -> Bool { [.dominates, .equal].contains(compare(other)) }
}
