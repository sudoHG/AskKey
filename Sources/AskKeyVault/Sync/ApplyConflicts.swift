import AskKeyDevices
import Foundation

/// Step 6 for versions that conflict, branches and cleanup tombstones (credential-sync spec →
/// Receiving; Conflicts, collisions and holds; Permissions → Under a reason). A conflicting
/// version's restriction is a `conflict` reason, because its resolution decides; its recycle
/// and shorter expiry go into the row until the resolution sets both. While frozen, only
/// restrictions apply: nothing here lifts a reason, loosens a cap or drops a recycle or a
/// shorter expiry, and an arrival that would is kept staged as `restricted` until the thaw.
extension SyncApplyTransaction {
    /// A version concurrent with this Mac's newest version of the original record, or equal to
    /// it with another digest. Its reason is named by its digest. A version an open conflict
    /// already dominates is stale or replayed, and is ignored. Otherwise it replaces each open
    /// conflicting version it dominates, whose reason lifts; the same open version arriving
    /// again refreshes its wrapping and completes a replacement a freeze held back.
    mutating func conflict(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        var record = record
        let known = try (record.payload.conflicts ?? []).map { (stored: $0, version: try $0.version()) }
        if known.contains(where: { $0.version.vector.compare(version.vector) == .dominates }) { return .ignored }
        // A credential bound here with no known version records its own content as an update on no base before
        // the arrival's restrictions reach its row, so its side never carries them (Astra R1-8).
        if let id = record.credentialID, record.payload.applied == nil, try tables.isBound(),
           try tables.builtVersion(record.itemID) == nil, try tables.pendingIntent(record.itemID) == nil,
           let row = try currentRow(id) {
            try store.recordSyncUnknownUpdate(tables, record: record, row: row)
        }
        let superseded = Set(known.filter { $0.version.digest != version.digest
            && version.vector.compare($0.version.vector) == .dominates }.map(\.version.digest))
        // A freeze lifts nothing: a resolution that would close a branch it names waits for the thaw (Fable R1-4).
        let withheld = try environment.frozen && (!superseded.isEmpty || namesOpenBranch(record))
        let lifted = withheld ? [] : superseded.map(\.rawValue)
        let previous = known.first { $0.version.digest == version.digest }?.stored
        var open = known.filter { withheld || !superseded.contains($0.version.digest) }.map(\.stored)
        if let previous, let index = open.firstIndex(of: previous) {
            if item.wrapEpoch > previous.wrapEpoch { open[index] = SyncStoredVersion(item) }
        } else {
            open.append(SyncStoredVersion(item))
        }
        if open != record.payload.conflicts ?? [] {
            record.payload.conflicts = open
            try tables.save(record)
        }
        if !withheld { try closeBranchesNamedByConflict(&record) }
        if let id = record.credentialID, previous == nil || !lifted.isEmpty {
            try touch(id, .conflict)
            let source = version.digest.rawValue, cap = arrival.content.conflictCap
            try updatePermission(id) { state in
                lifted.forEach { state.remove(.conflict, source: $0) }
                state.add(.conflict(source: source, cap: cap))
            }
            if lifted.isEmpty { try restrictRow(id) } else { try recomputeLimits(id, original: record) }
        }
        return withheld ? .restricted : .conflict
    }

    /// A branch creates no credential: it is shown as a conflict on its origin, whose credential
    /// takes the branch's restrictions under a `conflict` reason named by the branch's item ID,
    /// so a later version of the branch replaces the cap. A branch whose origin this Mac does
    /// not hold yet waits for it. While frozen, a later version that would loosen the cap, the
    /// recycle or the expiry adds only what it tightens and waits for the thaw.
    mutating func branch(_ record: SyncItemRecord?, origin: SyncItemRecord?) throws -> SyncApplyOutcome {
        guard let origin else { return .awaitingOrigin }
        let replaced = try record?.payload.applied.map(storedContent)
        let cap = arrival.content.conflictCap, source = version.itemID.rawValue
        if environment.frozen, let replaced, try replaced.conflictCap.strictness > cap.strictness
            || replaced.limits(now: environment.now).isLoosened(by: arrival.content.limits(now: environment.now)) {
            if let id = origin.credentialID {
                try touch(id, .conflict)
                let kept = CredentialPermission.strictest(cap, [replaced.conflictCap])
                try updatePermission(id) { $0.add(.conflict(source: source, cap: kept)) }
                try restrictRow(id)
            }
            return .restricted
        }
        var branch = record ?? SyncItemRecord(itemID: version.itemID, kind: .branch)
        try branch.apply(item)
        // A newer eligible version of a withdrawn branch makes it a conflict again (`HeldCovered.swift`).
        branch.payload.withdrawn = nil
        try tables.save(branch)
        if let id = origin.credentialID {
            try touch(id, .conflict)
            try updatePermission(id) { $0.add(.conflict(source: source, cap: cap)) }
            // Recomputing may loosen, which a freeze never does; adding is enough while it holds.
            if replaced == nil || environment.frozen {
                try restrictRow(id)
            } else {
                try recomputeLimits(id, original: origin)
            }
        }
        return .conflict
    }

    /// A cleanup tombstone is matched against its own branch record only, before any origin
    /// comparison, and closes the branch whatever the arrival order: the branch's `conflict`
    /// reason lifts, its recycle and shorter expiry leave the origin's row, later versions of the
    /// branch are ignored, and it deletes no credential, applies no restriction and opens no
    /// conflict. Lifting a reason is no restriction, so a frozen Mac keeps it staged. A Hide intent waits for the
    /// resolution that closed the branch, or a successor of it, to apply here (`awaitResolution`).
    mutating func cleanup(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        if let record, let current = try record.payload.applied?.version() {
            if current.digest == version.digest { return try wrapping(record) }
            switch version.vector.compare(current.vector) {
            case .dominated, .equal: return .ignored
            case .dominates, .concurrent: break
            }
        }
        if let held = try alreadyHeld() { return held }
        var origin = try version.originID.flatMap { try tables.itemRecord($0) }
        switch arrival.verdict {
        case .setAside: return .setAside
        case .staged: return .staged
        case .held: return try hold(.endedAdmission, on: origin)
        case .eligible: break
        }
        if environment.frozen { return .restricted }
        var branch = record ?? SyncItemRecord(itemID: version.itemID, kind: .branch)
        let last = try record.flatMap { try tables.newestOwn($0.itemID, applied: $0.payload.applied) }
        try branch.apply(item)
        branch.payload.closed = true
        try tables.retirePublications(ofClosed: &branch, by: version.resolves)
        // This Mac's own cleanup of the branch, unconfirmed, that this one meets in CloudKit is never saved over it, and
        // the branch is closed everywhere either way (#467 Astra R2-1).
        if let mine = try tables.builtVersion(version.itemID),
           try mine.value.version().vector.compare(version.vector) != .dominates {
            try tables.deleteOutbound(sequence: mine.sequence)
        }
        if var mine = origin, mine.payload.ownBranch == version.itemID.rawValue {
            try releaseClosedOwnBranch(&mine, last: last)
            origin = mine
        }
        if let origin, let id = origin.credentialID {
            let source = version.itemID.rawValue
            try updatePermission(id) { $0.remove(.conflict, source: source) }
            try recomputeLimits(id, original: origin)
            // A second cleanup closes nothing: the first left what waits for the resolution (#467 Fable R1-2).
            if last?.meaning != .cleanup { try awaitResolution(of: origin, branchVersion: last) }
        }
        return .closedBranch
    }
}
