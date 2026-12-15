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
        case .group, .newer: return .deferred
        }
    }

    /// The version rule: the credential row becomes the version's content, with the base the
    /// permission table gives, the recycle state with its local clock, and the effective
    /// permission. The record keeps the version, the replaced one as its fallback when another
    /// admission wrote it, and the state; what the version decides closes.
    private mutating func applyCredential(_ content: BackupSnapshot.Credential,
                                          record: SyncItemRecord?) throws -> SyncApplyOutcome {
        guard var row = arrival.record else { throw SyncContentError.invalid }
        var record = record ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let id = record.credentialID ?? UUID().uuidString
        // Name ownership decides an arrival whose name another credential here holds.
        if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(db), holder.id != id {
            if let bound = record.credentialID { try restrictDominating(bound) }
            return .nameTaken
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
        state.fulfillHideIntent(confirmedCurrent: content.permission)
        row.id = id
        row.permission = state.effective.rawValue
        try applyRecycleState(&row, previous: previous)
        if previous == nil {
            try store.credentialForPersistence(row).insert(db)
        } else {
            try store.credentialForPersistence(row).update(db)
        }
        record.credentialID = id
        record.payload.permission = state
        try record.apply(item)
        try tables.save(record)
        return .applied
    }

    /// A tombstone that dominates: the record keeps the deletion as its applied version, and
    /// the credential, if this Mac has it, moves to the Recycle Bin with its local clock.
    private mutating func applyDeletion(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        var record = record ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let lifted = try closeDecided(&record)
        try record.apply(item)
        try tables.save(record)
        if let id = record.credentialID {
            try touch(id, .deleted)
            try updatePermission(id) { state in lifted.forEach { state.remove(.conflict, source: $0) } }
            try restrictRow(id)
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

    /// Recycles the credential when the arrival recycles or deletes it, and shortens its
    /// expiry to the arrival's when that is earlier. Neither is ever undone here.
    mutating func restrictRow(_ id: String) throws {
        guard let current = try currentRow(id) else { return }
        try touch(id)
        var row = current
        let recycledAt: Date?
        switch arrival.content {
        case .credential(let content): recycledAt = content.deletedAt
        case .tombstone: recycledAt = environment.now
        case .group, .newer: recycledAt = nil
        }
        if let recycledAt {
            if let kept = row.deletedAt {
                try tables.keepRecycleClock(credentialID: id, deletedAt: kept)
            } else {
                row.deletedAt = sharedDateFormatter.string(from: recycledAt)
                try tables.startRecycleClock(credentialID: id, at: environment.now)
            }
        }
        if case .credential(let content) = arrival.content, let expiry = content.expiresAt {
            let stored = try row.expiresAt.map { value -> Date in
                guard let date = sharedDateFormatter.date(from: value) else {
                    throw VaultError.databaseError("Credential expiry is not a valid timestamp.")
                }
                return date
            }
            if stored.map({ expiry < $0 }) ?? true { row.expiresAt = sharedDateFormatter.string(from: expiry) }
        }
        guard row.deletedAt != current.deletedAt || row.expiresAt != current.expiresAt else { return }
        try store.credentialForPersistence(row).update(db)
    }

    /// The version's recycle state with the local recycle clock: a remote recycle of a
    /// credential not in the bin starts the clock now; a credential already in the bin keeps
    /// its time and clock, written from its `deleted_at` if missing; a restore ends the clock.
    private func applyRecycleState(_ row: inout CredentialRecord, previous: CredentialRecord?) throws {
        switch (previous?.deletedAt, row.deletedAt) {
        case (nil, nil):
            break
        case (nil, .some):
            try tables.startRecycleClock(credentialID: row.id, at: environment.now)
        case (.some(let kept), .some):
            row.deletedAt = kept
            try tables.keepRecycleClock(credentialID: row.id, deletedAt: kept)
        case (.some, nil):
            try tables.deleteRecycleClocks(credentialIDs: [row.id])
        }
    }

    /// Closes what an applied version of the original decides: every open conflicting version
    /// it dominates or names in `resolves`, and every open branch of the record whose current
    /// digest it names. Returns the `conflict` sources to lift.
    private mutating func closeDecided(_ record: inout SyncItemRecord) throws -> [Data] {
        var lifted: [Data] = []
        var open: [SyncStoredVersion] = []
        for stored in record.payload.conflicts ?? [] {
            let conflicting = try stored.version()
            if version.resolves.contains(conflicting.digest) || version.vector.compare(conflicting.vector) == .dominates {
                lifted.append(conflicting.digest.rawValue)
            } else {
                open.append(stored)
            }
        }
        record.payload.conflicts = open.isEmpty ? nil : open
        guard !version.resolves.isEmpty else { return lifted }
        for var branch in try tables.branchRecords(origin: version.itemID) where branch.payload.closed != true {
            guard let current = try branch.payload.applied?.version(), version.resolves.contains(current.digest) else {
                continue
            }
            branch.payload.closed = true
            try tables.save(branch)
            lifted.append(branch.itemID.rawValue)
        }
        return lifted
    }
}
