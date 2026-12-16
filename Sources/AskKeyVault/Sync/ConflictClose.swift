import AskKeyDevices
import Foundation

/// Closing a branch on arrival (credential-sync spec → Conflicts → Resolution plans; Permissions → Explicit
/// Hide). A Mac closes a branch when it holds a resolution naming the branch's digest, whether that resolution
/// applies or meets a newer edit of the original as a conflict, or an eligible cleanup tombstone on the branch
/// record. When the last decision closes, a Hide intent whose Hidden version is current is fulfilled.
extension SyncApplyTransaction {
    /// Closes every open branch of the original `record` whose current digest the arrival names in `resolves`,
    /// including a branch this Mac built for its own side, which then no longer stands for it unless a pending
    /// intent still builds on it. Returns the `conflict` sources to lift: the branches' item IDs.
    mutating func closeNamedBranches(_ record: inout SyncItemRecord) throws -> [Data] {
        guard !version.resolves.isEmpty else { return [] }
        var lifted: [Data] = []
        for var branch in try tables.branchRecords(origin: record.itemID) where branch.payload.closed != true {
            guard let current = try tables.newestOwn(branch.itemID, applied: branch.payload.applied),
                  version.resolves.contains(current.digest) else { continue }
            branch.payload.closed = true
            try tables.retirePublications(ofClosed: &branch)
            lifted.append(branch.itemID.rawValue)
            if record.payload.ownBranch == branch.itemID.rawValue, try tables.pendingIntent(record.itemID) == nil {
                record.payload.ownBranch = nil
            }
        }
        return lifted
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
        if var intent = try tables.pendingIntent(origin.itemID)?.value, intent.revision == nil, intent.action != .delete,
           let last, last.contentFormat == SyncItemVersion.contentFormat {
            intent.revision = last.content
            try tables.saveIntent(intent)
        }
        origin.payload.ownBranch = nil
        try tables.save(origin)
        for stored in origin.payload.conflicts ?? [] {
            reoffer.append(SyncInboundItem(version: try stored.version(), wrapEpoch: stored.wrapEpoch,
                                           systemFields: stored.systemFields))
        }
    }

    /// Whether the arrival names an open branch of the original in `resolves`.
    func namesOpenBranch(_ record: SyncItemRecord) throws -> Bool {
        guard !version.resolves.isEmpty else { return false }
        for branch in try tables.branchRecords(origin: record.itemID) where branch.payload.closed != true {
            if let current = try tables.newestOwn(branch.itemID, applied: branch.payload.applied),
               version.resolves.contains(current.digest) { return true }
        }
        return false
    }

    /// A conflicting arrival that is a resolution still closes the branches it names (Astra R1-4): the
    /// resolution decided them, even though a newer edit of the original makes it a conflict here.
    mutating func closeBranchesNamedByConflict(_ record: inout SyncItemRecord) throws {
        let lifted = try closeNamedBranches(&record)
        guard !lifted.isEmpty else { return }
        try tables.save(record)
        guard let id = record.credentialID else { return }
        try touch(id, .conflict)
        try updatePermission(id) { state in lifted.forEach { state.remove(.conflict, source: $0) } }
        try recomputeLimits(id, original: record)
    }

    /// Fulfils the credential's Hide intent once the last decision on it closed and the original's applied
    /// version, the confirmed current one, carries Hidden (Astra R1-3).
    mutating func fulfillHideIntent(_ id: String, original record: SyncItemRecord) throws {
        guard let applied = record.payload.applied,
              case .credential(let content) = try storedContent(applied) else { return }
        try updatePermission(id) { $0.fulfillHideIntent(confirmedCurrent: content.permission) }
    }
}
