import AskKeyDevices
import Foundation

/// Closing a branch on arrival (credential-sync spec → Conflicts → Resolution plans; Permissions → Explicit
/// Hide). A Mac closes a branch when it holds a resolution naming the branch's digest, whether that resolution
/// applies or meets a newer edit of the original as a conflict, or an eligible cleanup tombstone on the branch
/// record. When the last decision closes, a Hide intent whose Hidden version is current is fulfilled.
extension SyncApplyTransaction {
    /// Closes every open branch of the original `record` whose current digest, or applied digest, the arrival names
    /// in `resolves`: the resolver decided on what CloudKit held, so a newer version built here and unconfirmed
    /// retires with the branch (R6 Fable R1-2). That includes a branch this Mac built for its own side, which then
    /// no longer stands for it unless a pending intent still builds on it; that intent takes the branch's content
    /// first, since the version that carried it retires (R6 Fable R1-1 = Astra R1-1). Returns the `conflict`
    /// sources to lift: the branches' item IDs.
    mutating func closeNamedBranches(_ record: inout SyncItemRecord) throws -> [Data] {
        guard !version.resolves.isEmpty else { return [] }
        var lifted: [Data] = []
        for var branch in try tables.branchRecords(origin: record.itemID) where branch.payload.closed != true {
            guard let current = try namedVersion(of: branch) else { continue }
            let own = record.payload.ownBranch == branch.itemID.rawValue
            if own { try keepBranchContent(of: record, last: current) }
            branch.payload.closed = true
            try tables.retirePublications(ofClosed: &branch)
            lifted.append(branch.itemID.rawValue)
            if own, try tables.pendingIntent(record.itemID) == nil {
                record.payload.ownBranch = nil
            }
        }
        return lifted
    }

    /// The branch's newest version, built here or applied, when the arrival names it or the applied one.
    private func namedVersion(of branch: SyncItemRecord) throws -> SyncItemVersion? {
        guard let current = try tables.newestOwn(branch.itemID, applied: branch.payload.applied) else { return nil }
        if version.resolves.contains(current.digest) { return current }
        guard let applied = try branch.payload.applied?.version(), version.resolves.contains(applied.digest) else { return nil }
        return current
    }

    /// A pending intent with no revision and no deletion takes the content of this Mac's branch, `last`, as its
    /// revision, so the change it carries keeps this Mac's side once the branch's versions are gone.
    private func keepBranchContent(of origin: SyncItemRecord, last: SyncItemVersion?) throws {
        guard var intent = try tables.pendingIntent(origin.itemID)?.value, intent.revision == nil, intent.action != .delete,
              let last, last.contentFormat == SyncItemVersion.contentFormat else { return }
        intent.revision = last.content
        try tables.saveIntent(intent)
    }

    /// An applied version of the original that dominates the branch carrying this Mac's side replaces that side,
    /// so the branch no longer stands for it; the branch itself stays open until its resolution or cleanup.
    func releaseOwnBranch(_ record: inout SyncItemRecord) throws {
        guard let own = try tables.ownBranchVersion(record), version.vector.compare(own.vector) == .dominates else { return }
        record.payload.ownBranch = nil
    }

    /// A cleanup closed the branch carrying this Mac's side (Fable R1-1, R2-1; Astra R1-1). The branch's last
    /// content becomes the revision of a pending intent that has none, so the change it carries keeps this Mac's
    /// side; the original no longer names the branch; and its conflicting versions are offered again after the
    /// commit, so one that now dominates this Mac's side applies.
    mutating func releaseClosedOwnBranch(_ origin: inout SyncItemRecord, last: SyncItemVersion?) throws {
        try keepBranchContent(of: origin, last: last)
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
            if try namedVersion(of: branch) != nil { return true }
        }
        return false
    }

    /// A conflicting arrival that is a resolution still closes the branches it names (Astra R1-4): the
    /// resolution decided them, even though a newer edit of the original makes it a conflict here.
    mutating func closeBranchesNamedByConflict(_ record: inout SyncItemRecord) throws {
        let own = record.payload.ownBranch
        let lifted = try closeNamedBranches(&record)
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

    /// After a cleanup closed a branch whose last version here is `branchVersion`: the Hide intent is fulfilled only
    /// once the original's applied version dominates that version, that is, once the resolution that closed the
    /// branch, or a successor of it, has applied here. A cleanup is built only after its resolution is confirmed, so
    /// until then the applied version is not current, and the resolution decides at its apply (#467 Fable R1-1).
    func fulfillHideIntentAfterCleanup(_ origin: SyncItemRecord, branchVersion: SyncItemVersion?) throws {
        guard let branchVersion, let applied = try? tables.itemRecord(origin.itemID)?.payload.applied?.version(),
              applied.vector.compare(branchVersion.vector) == .dominates else { return }
        try tables.fulfillHideIntentIfCurrent(origin.itemID)
    }
}
