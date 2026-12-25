import AskKeyDevices
import Foundation

/// A credential row's recycle state and expiry, in the row's stored form.
struct SyncRowLimits: Equatable {
    var deletedAt: String?
    var expiresAt: String?

    /// Both together: recycled if either is, and the earlier expiry.
    func folding(_ other: SyncRowLimits) throws -> SyncRowLimits {
        let expiry: String?
        switch (try Self.date(expiresAt), try Self.date(other.expiresAt)) {
        case (let mine?, let theirs?): expiry = theirs < mine ? other.expiresAt : expiresAt
        case (nil, _): expiry = other.expiresAt
        case (_, nil): expiry = expiresAt
        }
        return SyncRowLimits(deletedAt: deletedAt ?? other.deletedAt, expiresAt: expiry)
    }

    /// Whether `other` drops a recycle or lengthens an expiry these limits impose.
    func isLoosened(by other: SyncRowLimits) throws -> Bool {
        if deletedAt != nil, other.deletedAt == nil { return true }
        guard let mine = try Self.date(expiresAt) else { return false }
        return try Self.date(other.expiresAt).map { $0 > mine } ?? true
    }

    private static func date(_ value: String?) throws -> Date? {
        try value.map {
            guard let date = sharedDateFormatter.date(from: $0) else {
                throw VaultError.databaseError("Credential expiry is not a valid timestamp.")
            }
            return date
        }
    }
}

extension SyncTables {
    /// `base` with the restrictions of every open conflicting version, open branch and open collision of the
    /// original `record` folded in: what the row carries while those decisions are open.
    func foldingOpenDecisions(of record: SyncItemRecord, into base: SyncRowLimits, now: Date) throws -> SyncRowLimits {
        var limits = base
        var open: [SyncStoredVersion] = record.payload.conflicts ?? []
        let branches = try scannedRecords(kind: .branch)
        var lost = Set(branches.refused.compactMap { $0.itemID?.rawValue })
        for branch in branches.readable where branch.payload.closed != true && branch.payload.withdrawn != true {
            if let applied = branch.payload.applied {
                guard try applied.version().originID == record.itemID,
                      branch.payload.createdHere != true || branch.itemID.rawValue == record.payload.ownBranch
                else { continue }
                open.append(applied)
                continue
            }
            // A kept branch built here and unconfirmed, or still queued, is open too (`HeldBuild.swift`); neither
            // names its origin in a record yet, so each is found by its keyed outbound row.
            guard branch.payload.createdHere != true else { continue }
            let isRead: Void? = try ifReadable {
                if let built = try builtVersion(branch.itemID)?.value {
                    let version = try built.version()
                    if version.originID == record.itemID {
                        open.append(SyncStoredVersion(SyncInboundItem(version: version, wrapEpoch: built.epoch)))
                    }
                } else if let queued = try heldPlan(branchID: branch.itemID), queued.value.originID == record.itemID.rawValue {
                    limits = try limits.folding(try intentLimits(queued.value.waiting, now: now))
                }
            }
            if isRead == nil { lost.insert(branch.itemID.rawValue) }
        }
        // An open branch of it whose own row, or the one of what was built for it, does not open, which its reason still
        // names, restricts the row by what only the row says any more, so nothing the row carries is loosened.
        if (record.payload.permission?.reasons ?? []).contains(where: { lost.contains($0.source) }),
           let id = record.credentialID, let row = try CredentialRecord.fetchOne(db, key: id) {
            limits = try limits.folding(SyncRowLimits(deletedAt: row.deletedAt, expiresAt: row.expiresAt))
        }
        open += try collisions(on: record.itemID)
        for stored in open {
            guard let content = try? SyncItemContent(try stored.version()) else {
                throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
            }
            limits = try limits.folding(content.limits(now: now))
        }
        return limits
    }

    /// The decisions still open on `itemID` that a credential row created for it takes at once: its undecided holds,
    /// a branch's included, and the `collision` reason of each collision of it still open (Fable R2-1). An apply's new
    /// row and a collision choice's new binding take them alike (#467 Astra R1-2, Fable R1-6).
    func attachOpenDecisions(of itemID: SyncID, to state: inout SyncPermissionState) throws {
        for source in try undecidedHolds(on: itemID) { state.openHold(source: source) }
        for stored in try collisions(on: itemID) {
            let version = try stored.version()
            guard let content = try? SyncItemContent(version) else {
                throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
            }
            state.add(.collision(source: version.digest.rawValue, cap: content.conflictCap))
        }
    }

    /// The open branches of the original `record`. A branch this Mac built no longer counts once it stopped
    /// standing for this Mac's side (Fable R1-11): a version that took it in applied, and only its cleanup,
    /// which other Macs need, is still to come. One whose original does not read, because the version built for it does
    /// not open, is passed over, so that it stops no other item. Its own original still has its `conflict` reason.
    func openBranches(of record: SyncItemRecord) throws -> [SyncItemRecord] {
        try readableRecords(kind: .branch).filter { branch in
            guard branch.payload.closed != true, branch.payload.withdrawn != true else { return false }
            if branch.payload.createdHere == true { return branch.itemID.rawValue == record.payload.ownBranch }
            return try (ifReadable { try branchOrigin(branch) } ?? nil) == record.itemID
        }
    }
}

extension SyncItemContent {
    /// What a version does to the row: a credential version its recycle state and expiry, a
    /// tombstone a recycle now.
    func limits(now: Date) -> SyncRowLimits {
        switch self {
        case .credential(let credential):
            return SyncRowLimits(deletedAt: credential.deletedAt.map { sharedDateFormatter.string(from: $0) },
                                 expiresAt: credential.expiresAt.map { sharedDateFormatter.string(from: $0) })
        case .tombstone: return SyncRowLimits(deletedAt: sharedDateFormatter.string(from: now))
        case .group, .newer: return SyncRowLimits()
        }
    }

    /// The cap its `conflict` reason has: its permission, or nothing for a tombstone.
    var conflictCap: CredentialPermission { permission ?? .allowed }
}

/// While a conflict is open, its recycle and shorter expiry stay in the row until the
/// resolution sets both (credential-sync spec → Permissions → Under a reason). The row's
/// recycle state and expiry are therefore the applied version's with every still-open conflict
/// of the original folded in, whatever the arrival order; they are computed again whenever a
/// version applies under an open conflict, a conflict is replaced or a decision closes.
extension SyncApplyTransaction {
    /// `base` with the restrictions of every open conflicting version, open branch and open
    /// collision of the original `record` folded in.
    func foldingOpenConflicts(of record: SyncItemRecord, into base: SyncRowLimits) throws -> SyncRowLimits {
        try tables.foldingOpenDecisions(of: record, into: base, now: environment.now)
    }

    /// Recomputes the row of the original's credential once a conflict on it was replaced or
    /// closed. The base is this Mac's own version's limits: a pending intent's recycle state and
    /// expiry, or a version built here, so a credential this Mac recycled and has not sent yet
    /// stays recycled; else the applied version's. With no applied credential version the row's
    /// own values stand for it, so recomputing never loosens them.
    mutating func recomputeLimits(_ id: String, original record: SyncItemRecord) throws {
        guard let current = try currentRow(id) else { return }
        var base = SyncRowLimits(deletedAt: current.deletedAt, expiresAt: current.expiresAt)
        if let own = try tables.ownLimits(record) {
            base = own
        } else if let applied = record.payload.applied {
            let content = try storedContent(applied)
            if case .credential = content { base = content.limits(now: environment.now) }
        }
        try writeLimits(id, try foldingOpenConflicts(of: record, into: base))
    }

    /// Recycles the credential when the arrival recycles or deletes it, and shortens its expiry
    /// to the arrival's when that is earlier. Neither is ever undone here.
    mutating func restrictRow(_ id: String) throws {
        guard let current = try currentRow(id) else { return }
        let limits = SyncRowLimits(deletedAt: current.deletedAt, expiresAt: current.expiresAt)
        try writeLimits(id, try limits.folding(arrival.content.limits(now: environment.now)))
    }

    /// Writes the limits to the row with the local recycle clock.
    mutating func writeLimits(_ id: String, _ limits: SyncRowLimits) throws {
        guard let current = try currentRow(id) else { return }
        try touch(id)
        var row = current
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try applyRecycleState(&row, previous: current)
        guard row.deletedAt != current.deletedAt || row.expiresAt != current.expiresAt else { return }
        try store.credentialForPersistence(row).update(db)
    }

    /// The recycle state with the local recycle clock: a remote recycle of a credential not in
    /// the bin starts the clock now; a credential already in the bin keeps its time and clock,
    /// written from its `deleted_at` if missing; a restore ends the clock.
    func applyRecycleState(_ row: inout CredentialRecord, previous: CredentialRecord?) throws {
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

    /// The content of a version this Mac stored, which was validated before it was stored.
    func storedContent(_ stored: SyncStoredVersion) throws -> SyncItemContent {
        guard let content = try? SyncItemContent(try stored.version()) else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        return content
    }
}
