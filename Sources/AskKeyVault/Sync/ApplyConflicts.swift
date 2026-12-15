import AskKeyDevices
import Foundation

/// Step 6 for versions that conflict, branches and cleanup tombstones (credential-sync spec →
/// Receiving; Conflicts, collisions and holds; Permissions → Under a reason). A conflicting
/// version's restriction is a `conflict` reason, because its resolution decides; its recycle
/// and shorter expiry go into the row until the resolution sets both.
extension SyncApplyTransaction {
    /// A version concurrent with this Mac's newest version of the original record, or equal to
    /// it with another digest. Its reason is named by its digest; it replaces any open
    /// conflicting version it dominates, whose reason lifts. The same open version arriving
    /// again only refreshes its wrapping, as the wrapping rule does for an applied one.
    mutating func conflict(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        var record = record
        var open: [SyncStoredVersion] = []
        var lifted: [Data] = []
        let known = record.payload.conflicts ?? []
        if let index = try known.firstIndex(where: { try $0.version().digest == version.digest }) {
            guard item.wrapEpoch > known[index].wrapEpoch else { return .conflict }
            record.payload.conflicts?[index] = SyncStoredVersion(item)
            try tables.save(record)
            return .conflict
        }
        for stored in known {
            let conflicting = try stored.version()
            if version.vector.compare(conflicting.vector) == .dominates {
                lifted.append(conflicting.digest.rawValue)
            } else {
                open.append(stored)
            }
        }
        record.payload.conflicts = open + [SyncStoredVersion(item)]
        try tables.save(record)
        if let id = record.credentialID {
            try restrictUnderConflict(id, source: version.digest.rawValue, lifting: lifted)
        }
        return .conflict
    }

    /// A branch creates no credential: it is shown as a conflict on its origin, whose credential
    /// takes the branch's restrictions under a `conflict` reason named by the branch's item ID,
    /// so a later version of the branch replaces the cap. A branch whose origin this Mac does
    /// not hold yet waits for it.
    mutating func branch(_ record: SyncItemRecord?, origin: SyncItemRecord?) throws -> SyncApplyOutcome {
        guard let origin else { return .awaitingOrigin }
        var branch = record ?? SyncItemRecord(itemID: version.itemID, kind: .branch)
        try branch.apply(item)
        try tables.save(branch)
        if let id = origin.credentialID {
            try restrictUnderConflict(id, source: version.itemID.rawValue, lifting: [])
        }
        return .conflict
    }

    /// A cleanup tombstone is matched against its own branch record only, before any origin
    /// comparison, and closes the branch whatever the arrival order: the branch's `conflict`
    /// reason lifts, later versions of the branch are ignored, and it deletes no credential,
    /// applies no restriction and opens no conflict. Lifting a reason is no restriction, so a
    /// frozen Mac keeps it staged until the thaw.
    mutating func cleanup(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        if let record, let current = try record.payload.applied?.version() {
            if current.digest == version.digest { return try wrapping(record) }
            switch version.vector.compare(current.vector) {
            case .dominated, .equal: return .ignored
            case .dominates, .concurrent: break
            }
        }
        if let held = try alreadyHeld() { return held }
        let origin = try version.originID.flatMap { try tables.itemRecord($0) }
        switch arrival.verdict {
        case .setAside: return .setAside
        case .staged: return .staged
        case .held: return try hold(.endedAdmission, on: origin)
        case .eligible: break
        }
        if environment.frozen { return .restricted }
        var branch = record ?? SyncItemRecord(itemID: version.itemID, kind: .branch)
        try branch.apply(item)
        branch.payload.closed = true
        try tables.save(branch)
        if let id = origin?.credentialID {
            let source = version.itemID.rawValue
            try updatePermission(id) { $0.remove(.conflict, source: source) }
        }
        return .closedBranch
    }

    /// Opens or updates the `conflict` reason with the arrival's permission as its cap, lifts
    /// `lifted`, and puts the arrival's recycle and shorter expiry into the row. A tombstone
    /// carries no permission, so its reason caps nothing; its recycle still applies.
    private mutating func restrictUnderConflict(_ id: String, source: Data, lifting lifted: [Data]) throws {
        try touch(id, .conflict)
        let cap = arrival.content.permission ?? .allowed
        try updatePermission(id) { state in
            lifted.forEach { state.remove(.conflict, source: $0) }
            state.add(.conflict(source: source, cap: cap))
        }
        try restrictRow(id)
    }
}
