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
        for source in try closeDecided(&record) { state.remove(.conflict, source: source) }
        for source in try closeCollisions(of: record.itemID, liftingReasons: false, where: version.supersedes) {
            state.remove(.collision, source: source)
        }
        if previous == nil {
            for source in try tables.undecidedHolds(on: version.itemID) { state.openHold(source: source) }
            // A row created while a collision of its item stays open takes that collision's reason (Fable R2-1).
            for stored in try tables.collisions(on: version.itemID) {
                state.add(.collision(source: try stored.version().digest.rawValue, cap: try storedContent(stored).conflictCap))
            }
        }
        state.fulfillHideIntent(confirmedCurrent: content.permission)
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
        let lifted = try closeDecided(&record)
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

    /// A dominating version's restrictions alone, while its content waits: the base lowers by
    /// the permission table (Hidden hides; with the setting off an Allow lowers nothing below
    /// Ask every time), the credential is recycled, and a shorter expiry applies.
    mutating func restrictDominating(_ id: String) throws {
        if let permission = arrival.content.permission {
            let allowRemote = environment.allowRemote
            try updatePermission(id) { $0.applyRestriction(permission: permission, allowRemote: allowRemote) }
        }
        try restrictRow(id)
    }

    /// Closes what an applied version of the original decides: every open conflicting version
    /// it dominates or names in `resolves`, and every open branch of the record whose current
    /// digest it names. Returns the `conflict` sources to lift.
    private mutating func closeDecided(_ record: inout SyncItemRecord) throws -> [Data] {
        var lifted: [Data] = []
        var open: [SyncStoredVersion] = []
        for stored in record.payload.conflicts ?? [] {
            let conflicting = try stored.version()
            // The conflicting version itself applying, offered again once this Mac's side gave way, closes it too.
            let decided: Bool = conflicting.digest == version.digest || version.resolves.contains(conflicting.digest)
            if decided || version.vector.compare(conflicting.vector) == .dominates {
                lifted.append(conflicting.digest.rawValue)
            } else {
                open.append(stored)
            }
        }
        record.payload.conflicts = open.isEmpty ? nil : open
        lifted += try closeNamedBranches(&record)
        try releaseOwnBranch(&record)
        return lifted
    }
}

extension SyncItemVersion {
    /// Whether this version supersedes a held collision of its item: it dominates it, or it is
    /// that version applying now.
    func supersedes(_ held: SyncItemVersion) -> Bool {
        held.digest == digest || vector.compare(held.vector) == .dominates
    }
}
