import AskKeyDevices
import Foundation

/// Closing a branch on arrival (credential-sync spec → Conflicts → Resolution plans; Permissions → Explicit
/// Hide). A Mac closes a branch when it holds a resolution naming the branch's digest, whether that resolution
/// applies or meets a newer edit of the original as a conflict, or an eligible cleanup tombstone on the branch
/// record. When the last decision closes, a Hide intent whose Hidden version is current is fulfilled.
extension SyncTables {
    /// Closes what `version` of the original decides as it applies here, by an arrival or by a collision's Rename or
    /// Keep Both (#467 Astra R1-1, Fable R2-1): every open conflicting version it dominates or names in `resolves`,
    /// every open branch whose current digest it names, and this Mac's branch once it dominates it. Returns the
    /// `conflict` sources to lift.
    func closeDecided(_ record: inout SyncItemRecord, by version: SyncItemVersion) throws -> [Data] {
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
        lifted += try closeNamedBranches(&record, by: version)
        try releaseOwnBranch(&record, by: version)
        return lifted
    }

    /// Closes every open branch of the original `record` whose current digest, or applied digest, `version` names
    /// in `resolves`: the resolver decided on what CloudKit held, so a newer version built here and unconfirmed
    /// retires with the branch (R6 Fable R1-2). That includes a branch this Mac built for its own side, which then
    /// no longer stands for it unless a pending intent still builds on it; that intent takes the branch's content
    /// first, since the version that carried it retires (R6 Fable R1-1 = Astra R1-1). Returns the `conflict`
    /// sources to lift: the branches' item IDs.
    func closeNamedBranches(_ record: inout SyncItemRecord, by version: SyncItemVersion) throws -> [Data] {
        guard !version.resolves.isEmpty else { return [] }
        var lifted: [Data] = []
        for var branch in try branchRecords(origin: record.itemID) where branch.payload.closed != true {
            guard let current = try namedVersion(of: branch, by: version) else { continue }
            let own = record.payload.ownBranch == branch.itemID.rawValue
            if own { try keepBranchContent(of: record, last: current) }
            branch.payload.closed = true
            try retirePublications(ofClosed: &branch, by: version.resolves)
            lifted.append(branch.itemID.rawValue)
            if own, try pendingIntent(record.itemID) == nil {
                record.payload.ownBranch = nil
            }
        }
        return lifted
    }

    /// The branch's newest version, built here or applied, when `version` names it or the applied one.
    func namedVersion(of branch: SyncItemRecord, by version: SyncItemVersion) throws -> SyncItemVersion? {
        guard let current = try newestOwn(branch.itemID, applied: branch.payload.applied) else { return nil }
        if version.resolves.contains(current.digest) { return current }
        guard let applied = try branch.payload.applied?.version(), version.resolves.contains(applied.digest) else { return nil }
        return current
    }

    /// A pending intent with no revision and no deletion takes the content of this Mac's branch, `last`, as its
    /// revision, so the change it carries keeps this Mac's side once the branch's versions are gone.
    func keepBranchContent(of origin: SyncItemRecord, last: SyncItemVersion?) throws {
        guard var intent = try pendingIntent(origin.itemID)?.value, intent.revision == nil, intent.action != .delete,
              let last, last.contentFormat == SyncItemVersion.contentFormat else { return }
        intent.revision = last.content
        try saveIntent(intent)
    }

    /// A version of the original that applies here and dominates the branch carrying this Mac's side replaces that
    /// side, so the branch no longer stands for it; the branch itself stays open until its resolution or cleanup.
    func releaseOwnBranch(_ record: inout SyncItemRecord, by version: SyncItemVersion) throws {
        guard let own = try ownBranchVersion(record), version.vector.compare(own.vector) == .dominates else { return }
        record.payload.ownBranch = nil
    }
}

extension SyncApplyTransaction {
    /// A cleanup closed the branch carrying this Mac's side (Fable R1-1, R2-1; Astra R1-1). The branch's last
    /// content becomes the revision of a pending intent that has none, so the change it carries keeps this Mac's
    /// side; the original no longer names the branch; and its conflicting versions are offered again after the
    /// commit, so one that now dominates this Mac's side applies.
    mutating func releaseClosedOwnBranch(_ origin: inout SyncItemRecord, last: SyncItemVersion?) throws {
        try tables.keepBranchContent(of: origin, last: last)
        origin.payload.ownBranch = nil
        try tables.save(origin)
        try reofferConflicts(of: origin)
    }

    /// Offers the original's open conflicting versions again after the commit.
    private mutating func reofferConflicts(of origin: SyncItemRecord) throws {
        for stored in origin.payload.conflicts ?? [] {
            reoffer.append(SyncInboundItem(version: try stored.version(), wrapEpoch: stored.wrapEpoch,
                                           systemFields: stored.systemFields))
        }
    }

    /// Whether the arrival names an open branch of the original in `resolves`.
    func namesOpenBranch(_ record: SyncItemRecord) throws -> Bool {
        guard !version.resolves.isEmpty else { return false }
        for branch in try tables.branchRecords(origin: record.itemID) where branch.payload.closed != true {
            if try tables.namedVersion(of: branch, by: version) != nil { return true }
        }
        return false
    }

    /// A conflicting arrival that is a resolution still closes the branches it names (Astra R1-4): the
    /// resolution decided them, even though a newer edit of the original makes it a conflict here.
    mutating func closeBranchesNamedByConflict(_ record: inout SyncItemRecord) throws {
        let own = record.payload.ownBranch
        let lifted = try tables.closeNamedBranches(&record, by: version)
        guard !lifted.isEmpty else { return }
        try tables.save(record)
        // This Mac's branch no longer stands for its side, so its conflicting versions, this one included, meet the
        // original again after the commit, as when a cleanup closes the branch.
        if own != nil, record.payload.ownBranch == nil { try reofferConflicts(of: record) }
        guard let id = record.credentialID else { return }
        try touch(id, .conflict)
        try updatePermission(id) { state in lifted.forEach { state.remove(.conflict, source: $0) } }
        try recomputeLimits(id, original: record)
    }

    /// After a cleanup closed a branch whose last version here is `branchVersion`. A cleanup is built only after its
    /// resolution is confirmed, so until the original's applied version dominates that version, the resolution, or a
    /// successor of it, has not applied here and the applied version is not current. The original then keeps the
    /// branch's vector (`SyncRecordPayload.awaitedResolution`), and no conflicting side offered again, local change or
    /// confirmation fulfils the Hide intent before that version decides at its apply (#467 Fable R1-1, R1-2). Once the
    /// applied version dominates it, or is the resolution or a successor of it, the wait is over: the intent is fulfilled if
    /// that version is current and Hidden, and else once the Hidden version published over it is confirmed.
    func awaitResolution(of origin: SyncItemRecord, branchVersion: SyncItemVersion?) throws {
        guard let branchVersion, var record = try tables.itemRecord(origin.itemID) else { return }
        let cleanup = SyncAwaitedCleanup(version)
        if let applied = try? record.payload.applied?.version() {
            if applied.vector.compare(branchVersion.vector) == .dominates || cleanup.follows(applied, seen: applied.vector) {
                return try tables.fulfillHideIntentIfCurrent(origin.itemID)
            }
        }
        var marker = SyncVersionReference(branchVersion)
        if let earlier = record.payload.awaitedResolution {
            // An earlier marker that does not read stays as it is. So does one whose vector and this one's hold more than
            // 1,024 entries together: no version could dominate both. Only their resolutions clear it then.
            marker = (try? branchVersion.vector.merged(with: earlier.vector())).map {
                SyncVersionReference(digest: branchVersion.digest, vector: $0)
            } ?? earlier
        }
        record.payload.awaitedResolution = marker
        record.payload.awaitedCleanups = (record.payload.awaitedCleanups ?? []) + [cleanup]
        try tables.save(record)
    }
}
