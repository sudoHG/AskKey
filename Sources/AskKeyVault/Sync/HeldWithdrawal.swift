import AskKeyDevices
import Foundation
import GRDB

/// Withdrawal (credential-sync spec → Receiving, step 2; Holds). A Remove, or the Rotate that lists a Leave, adds
/// the `withdrawn` reason to every credential whose applied version the departing admission wrote and that is not
/// eligible: that version is held, as an arrival from an ended admission is, with an undecided hold and the reason,
/// Hidden, until the person keeps or discards it, unless an accepted conflict side already covers it (Astra R1-8).
/// A fallback that is no longer eligible is dropped, so Discard never returns to it. The departure reclassifies
/// every other version it wrote that this Mac stored too (Astra R1-5, R2-4): a conflict side of a credential or
/// group leaves the conflict for the hold, with its reason and limits; an applied branch is withdrawn, no conflict
/// while it is, but still open to a newer eligible version of it (Astra R2-1); an applied group returns to its
/// eligible fallback, or to none, and its automatic Discard follows at the next build. This Mac's own unsent
/// recycle and expiry stay in every row it recomputes (Astra R1-7). A held name collision it wrote becomes a hold too
/// (#477 Neon R1-2), so no choice for a collision applies it. A choice at a fork withdraws the same way what the Macs
/// of the branch left wrote (`SyncEligibility.withdraws`).
extension Vault {
    /// Withdraws, under the background exclusive change and in one transaction, what the chain view in `context`
    /// no longer makes eligible; the receiver calls it at the chain step, after a Remove or the Rotate that lists a
    /// Leave and before the fetch's items apply. `leaving` is the state at the fork while the branch this Mac followed
    /// before a choice is not settled yet (`SyncTables.recordExposure`). It records Credentials to Change for every
    /// departure first, while the versions current at the departure are still current here (Fable R1-5). Every
    /// credential it restricts is revalidated. Replayed, it finds the same versions held and changes nothing. An item
    /// whose own row does not open is passed over, since nothing says who wrote its version (`syncUnreadableRecords`).
    /// Returns the withdrawn versions' digests, without the collisions', which were never accepted here.
    @discardableResult
    package func withdrawSyncVersions(context: SyncApplyContext, leaving: SyncChainState? = nil) throws -> [SyncDigest] {
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        var withdrawn: [SyncDigest] = []
        _ = try applySyncStep(context: context) { store, db, environment in
            guard let tables = try store.syncTables(in: db) else { throw SyncStorageError.unavailable }
            let state = environment.eligibility.state
            for exposure in state.exposures { try tables.recordExposure(exposure, leaving: leaving) }
            // The branch left had removed them, and the one chosen has not.
            for member in state.members { try tables.delete(.exposures, where: ["entry_id": member.digest.rawValue]) }
            var changed = Set<String>()
            var groupsChanged = false
            for record in try tables.readableRecords(kind: .credential) {
                withdrawn += try store.withdrawCredential(tables, record, environment: environment, changed: &changed)
            }
            for record in try tables.readableRecords(kind: .branch) {
                if let digest = try store.withdrawBranch(tables, record, environment: environment, changed: &changed) {
                    withdrawn.append(digest)
                }
            }
            for record in try tables.readableRecords(kind: .group) {
                withdrawn += try store.withdrawGroup(tables, record, environment: environment, groupsChanged: &groupsChanged)
            }
            return SyncApplyStep(outcomes: [], changed: changed, groupsChanged: groupsChanged)
        }
        // Before the moves: a covering side offered again gives way to a dominating collision, whatever its writer.
        try holdEndedSyncCollisions(context: context)
        // A covering side found stored applies over a permission or recycle change made on the withdrawn version,
        // through the same move as a covering arrival (Astra R1-2).
        try retrySyncCoveringMoves(context: context)
        return withdrawn
    }

    /// Offers again every stored conflict side that covers a version this Mac's unsent change of only the permission
    /// or recycle state was made over (`SyncTables.coveringMoves`): each applies, and the change moves onto it. A
    /// withdrawal calls it after its transaction; the thaw (T9c) calls it once the freeze lifts, since a frozen Mac
    /// applies only restrictions, and a replayed withdrawal finds what an interruption left. Returns an outcome per
    /// side offered.
    @discardableResult
    package func retrySyncCoveringMoves(context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let offers = try store.readSyncTables { try $0.coveringMoves(eligibility: context.eligibility) }
        guard !offers.isEmpty else { return [] }
        var local = context
        local.isLocalReoffer = true
        return try applySyncItems(offers, context: local)
    }
}

extension VaultStore {
    /// Holds `stored` when the chain view no longer makes it eligible: nil when it is eligible, or already decided.
    /// One an accepted conflict side of `record` covers is decided at once, as covered.
    private func withdrawnVersion(_ tables: SyncTables, _ stored: SyncStoredVersion?, of record: SyncItemRecord?,
                                  environment: SyncApplyEnvironment) throws -> (version: SyncItemVersion, covered: Bool)? {
        guard let stored else { return nil }
        let version = try stored.version()
        guard environment.eligibility.withdraws(version, wrapEpoch: stored.wrapEpoch) else { return nil }
        // One whose row does not open is held anew, undecided.
        let existing = try tables.ifReadable { try tables.heldRow(itemID: version.itemID, digest: version.digest) } ?? nil
        if existing?.arrival.decided == true { return nil }
        if existing?.reason != .endedAdmission {
            try tables.hold(SyncInboundItem(version: version, wrapEpoch: stored.wrapEpoch, systemFields: stored.systemFields),
                            reason: .endedAdmission)
        }
        // A branch is covered by its original's eligible versions too, as on arrival (Astra R1-8), unless those do not
        // read.
        var side = try tables.coveringConflictSide(record, of: version, eligibility: environment.eligibility)
        if side == nil, version.kind == .branch {
            side = try tables.ifReadable {
                try tables.coveringOwnVersion(record, of: version, eligibility: environment.eligibility)
            } ?? nil
        }
        guard let side else { return (version, false) }
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .covered,
                              covering: SyncVersionReference(side))
        return (version, true)
    }

    /// Drops a fallback the chain view no longer makes eligible.
    private func dropIneligibleFallback(_ tables: SyncTables, _ record: inout SyncItemRecord,
                                        environment: SyncApplyEnvironment) throws {
        guard let fallback = record.payload.fallback,
              environment.eligibility.withdraws(try fallback.version(), wrapEpoch: fallback.wrapEpoch) else { return }
        record.payload.fallback = nil
        try tables.save(record)
    }

    /// Moves the conflict sides the departing admission wrote out of `record` into holds; returns those whose hold
    /// stays open, and every moved digest.
    private func withdrawConflictSides(_ tables: SyncTables, _ record: inout SyncItemRecord,
                                       environment: SyncApplyEnvironment) throws -> (open: [Data], moved: [SyncDigest]) {
        guard let conflicts = record.payload.conflicts else { return ([], []) }
        var kept: [SyncStoredVersion] = []
        var withdrawn: [SyncStoredVersion] = []
        for stored in conflicts {
            let version = try stored.version()
            guard environment.eligibility.withdraws(version, wrapEpoch: stored.wrapEpoch) else {
                kept.append(stored)
                continue
            }
            withdrawn.append(stored)
        }
        guard !withdrawn.isEmpty else { return ([], []) }
        record.payload.conflicts = kept.isEmpty ? nil : kept
        try tables.save(record)
        var open: [Data] = []
        var moved: [SyncDigest] = []
        for stored in withdrawn {
            guard let held = try withdrawnVersion(tables, stored, of: record, environment: environment) else { continue }
            moved.append(held.version.digest)
            if !held.covered { open.append(held.version.digest.rawValue) }
        }
        return (open, moved)
    }

    fileprivate func withdrawCredential(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                        changed: inout Set<String>) throws -> [SyncDigest] {
        var record = record
        try dropIneligibleFallback(tables, &record, environment: environment)
        let sides = try withdrawConflictSides(tables, &record, environment: environment)
        var digests = sides.moved
        let applied = try withdrawnVersion(tables, record.payload.applied, of: record, environment: environment)
        if let applied { digests.append(applied.version.digest) }
        guard let id = record.credentialID, !digests.isEmpty else { return digests }
        let lifted = sides.moved.map(\.rawValue)
        let change = try updateSyncPermission(tables.db, credentialID: id) { state in
            for source in lifted { state.remove(.conflict, source: source) }
            for source in sides.open { state.openHold(source: source) }
            if let applied, !applied.covered {
                state.openHold(source: applied.version.digest.rawValue)
                state.add(.withdrawn(source: applied.version.digest.rawValue))
            }
        }
        if change?.changed == true { changed.insert(id) }
        if !lifted.isEmpty { try recomputeReadableLimits(tables, id, record, environment, &changed) }
        return digests
    }

    /// An open branch from the departing admission: held and withdrawn, so it is no conflict while it is, its
    /// `conflict` reason lifted from its original's credential and its recycle and shorter expiry taken out of that
    /// row. One that an eligible version of its original, or a conflict side of it, already covers opens no hold, as
    /// it would be ignored on arrival (Astra R1-8). One withdrawn before whose held row does not open is held anew.
    fileprivate func withdrawBranch(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                    changed: inout Set<String>) throws -> SyncDigest? {
        guard record.payload.closed != true, record.payload.createdHere != true, let stored = record.payload.applied else { return nil }
        if record.payload.withdrawn == true {
            let digest = try stored.version().digest
            let opens = try tables.ifReadable { try tables.heldRow(itemID: record.itemID, digest: digest) } != nil
            if opens { return nil }
        }
        // The branch is withdrawn though its original's row does not open.
        let origin = try tables.ifReadable { try stored.version().originID.flatMap { try tables.itemRecord($0) } } ?? nil
        guard let withdrawn = try withdrawnVersion(tables, stored, of: origin, environment: environment) else { return nil }
        let version = withdrawn.version
        var branch = record
        branch.payload.withdrawn = true
        try tables.save(branch)
        guard let origin, let id = origin.credentialID else { return version.digest }
        let source = record.itemID.rawValue, held = version.digest.rawValue
        let change = try updateSyncPermission(tables.db, credentialID: id) { state in
            state.remove(.conflict, source: source)
            if !withdrawn.covered { state.openHold(source: held) }
        }
        // The covered branch may have been the last decision (#466 Astra R1-5).
        if withdrawn.covered { try tables.fulfillHideIntentIfCurrent(origin.itemID) }
        if change?.changed == true { changed.insert(id) }
        try recomputeReadableLimits(tables, id, origin, environment, &changed)
        return version.digest
    }

    /// `recomputeSyncLimits`, or no change to the row's limits when a row they come from does not open.
    private func recomputeReadableLimits(_ tables: SyncTables, _ id: String, _ original: SyncItemRecord,
                                         _ environment: SyncApplyEnvironment, _ changed: inout Set<String>) throws {
        let isChanged = try tables.ifReadable {
            try recomputeSyncLimits(tables, credentialID: id, original: original, now: environment.now)
        }
        if isChanged == true { changed.insert(id) }
    }

    /// A group from the departing admission: its conflict sides leave for holds, and an applied version returns to
    /// its eligible fallback, or to none, in the stored group list too; its automatic Discard publishes that at the
    /// next build (`HeldBuild.swift`).
    fileprivate func withdrawGroup(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                   groupsChanged: inout Bool) throws -> [SyncDigest] {
        var record = record
        try dropIneligibleFallback(tables, &record, environment: environment)
        let before = try tables.groupNames(record)
        var digests = try withdrawConflictSides(tables, &record, environment: environment).moved
        if let applied = try withdrawnVersion(tables, record.payload.applied, of: record, environment: environment) {
            digests.append(applied.version.digest)
            record.payload.applied = try tables.eligibleFallback(record)
            record.payload.fallback = nil
            try tables.save(record)
        }
        guard !digests.isEmpty else { return [] }
        if try updateSyncStoredGroups(tables, removing: before, adding: try tables.groupNames(record), of: record.itemID) {
            groupsChanged = true
        }
        return digests
    }

    /// Recomputes the row of `original`'s credential, as an apply's `recomputeLimits` does: from this Mac's own
    /// limits, a pending change's recycle and expiry or a version built here, else the applied version's, with
    /// every decision still open folded in and the recycle clock kept. Returns whether the row changed.
    func recomputeSyncLimits(_ tables: SyncTables, credentialID id: String, original: SyncItemRecord,
                             now: Date) throws -> Bool {
        guard let current = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) else { return false }
        var base = SyncRowLimits(deletedAt: current.deletedAt, expiresAt: current.expiresAt)
        if let own = try tables.ownLimits(original) {
            base = own
        } else if let applied = try original.payload.applied?.version(), let content = try? SyncItemContent(applied),
                  case .credential = content {
            base = content.limits(now: now)
        }
        let limits = try tables.foldingOpenDecisions(of: original, into: base, now: now)
        var row = current
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try recycleClock(tables, &row, previous: current, now: now)
        guard row.deletedAt != current.deletedAt || row.expiresAt != current.expiresAt else { return false }
        try credentialForPersistence(row).update(tables.db)
        return true
    }
}
