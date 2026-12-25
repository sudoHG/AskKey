import AskKeyDevices
import Foundation
import GRDB

/// The writes of a hold's decision, in the caller's transaction (`HeldDecision.swift`). Each marks the held row
/// decided with its covering base and records the covering version's intent. A row a decision writes follows
/// T8a's row writes: a row created while frozen takes `freeze`, every decision still open on the item keeps its
/// recycle and shorter expiry in the row, with the local recycle clock, and a waiting change of the permission or
/// recycle state stays here as well as being published (Astra R1-8, Fable R1-4, R1-7).
extension VaultStore {
    /// A removed Mac saved an older version again. Close just the checked hold, leaving the earlier Keep in place.
    func closeCoveredSyncHold(_ tables: SyncTables, _ hold: SyncHold, by base: SyncVersionReference) throws -> [String] {
        try tables.decideHeld(itemID: hold.itemID, digest: hold.digest, decision: .covered, covering: base)
        guard let id = hold.credentialID else { return [] }
        let change = try updateSyncPermission(tables.db, credentialID: id) { $0.closeHold(source: hold.digest.rawValue) }
        return change == nil ? [] : [id]
    }

    /// Returns the credentials whose row changed.
    func decideSyncHold(_ tables: SyncTables, _ open: SyncOpenHold, choice: SyncHoldChoice,
                        prepared: SyncHoldPreparation, rows: SyncResolutionRows) throws -> [String] {
        switch open.hold.kind {
        case .cleanup: return try discardSyncHeldCleanup(tables, open.held)
        case .branch: return try decideSyncHeldBranch(tables, open.held, choice: choice, prepared: prepared, rows: rows)
        case .credential:
            return choice == .keep ? try keepSyncHeld(tables, open.held, rows: rows)
                : try discardSyncHeld(tables, open.held, rows: rows)
        }
    }

    /// Keep for a held credential version.
    func keepSyncHeld(_ tables: SyncTables, _ held: SyncInboundItem, rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        let source = version.digest.rawValue
        var record = try tables.itemRecord(version.itemID) ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        try releaseOrphanedOwnBranch(tables, &record)
        let base = try tables.coveringBase([version], record: record)
        // The waiting change is classified before anything is decided, by the mark a decision leaves (Astra R1-1): what
        // does not fold in, a local edit or deletion, whatever version it was made on, becomes a branch.
        var waiting = try tables.takeWaitingSend(record)
        let folded = waiting.flatMap { tables.foldedChange($0, keeping: version.digest) }
        if folded != nil { waiting = nil }
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .keep, covering: base)
        let kept = try SyncTables.credential(of: version)
        var changed: [String] = []
        var state = record.payload.permission
        // The waiting change's branch is allocated now, and its cap applies at once, as an arrived branch's does
        // (Astra R2-2); its build adds the same reason again.
        let keptBranch: (id: SyncID, cap: CredentialPermission)? = try waiting.map { (SyncID.random(), try tables.waitingCap($0)) }
        if let kept, var row = rows.other {
            let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db)
            if let holder, holder.id != record.credentialID { throw VaultError.credentialNameConflict(kept.name) }
            let previous = try record.credentialID.flatMap {
                try CredentialRecord.fetchOne(tables.db, key: $0).map(authenticatedCredential)
            }
            var updated = state ?? SyncPermissionTable.initial(.arrival(remote: kept.permission), own: kept.permission,
                                                               allowRemote: rows.allowRemote)
            updated.applyVersion(permission: kept.permission, allowRemote: rows.allowRemote)
            // A permission the person chose only makes the kept version's stricter (Fable R1-1).
            if let chosen = folded?.permission { updated.base = .strictest(updated.base, [chosen]) }
            if let keptBranch { updated.add(.conflict(source: keptBranch.id.rawValue, cap: keptBranch.cap)) }
            updated.closeHold(source: source)
            updated.remove(.withdrawn, source: source)
            if previous == nil {
                for other in try tables.undecidedHolds(on: version.itemID) { updated.openHold(source: other) }
                if try tables.freezesNewRows() { updated.add(.freeze) }
            }
            row.id = record.credentialID ?? UUID().uuidString
            row.permission = updated.effective.rawValue
            var limits = SyncRowLimits(deletedAt: row.deletedAt ?? folded?.recycledAt, expiresAt: row.expiresAt)
            if let waiting { limits = try limits.folding(try tables.intentLimits(waiting, now: rows.now)) }
            limits = try tables.foldingOpenDecisions(of: record, into: limits, now: rows.now)
            row.deletedAt = limits.deletedAt
            row.expiresAt = limits.expiresAt
            try recycleClock(tables, &row, previous: previous, now: rows.now)
            if previous == nil {
                try credentialForPersistence(row).insert(tables.db)
            } else {
                try credentialForPersistence(row).update(tables.db)
            }
            record.credentialID = row.id
            record.payload.deleted = nil
            state = updated
            changed.append(row.id)
        } else if kept == nil {
            // A kept deletion: the credential goes to the Recycle Bin, as an applied tombstone moves it.
            record.payload.deleted = true
            if let id = record.credentialID, try recycleForDiscard(tables, credentialID: id, now: rows.now) {
                changed.append(id)
            }
            state?.closeHold(source: source)
            state?.remove(.withdrawn, source: source)
            if let keptBranch { state?.add(.conflict(source: keptBranch.id.rawValue, cap: keptBranch.cap)) }
        }
        record.payload.permission = state
        try tables.save(record)
        if let id = record.credentialID, let state {
            _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = state }
            if !changed.contains(id) { changed.append(id) }
        }
        try tables.saveIntent(try keptIntent(record, kept: kept, base: base, folded: folded, state: state))
        if let waiting, let keptBranch {
            try queueKeptBranch(tables, origin: record.itemID, branch: keptBranch.id, waiting: waiting)
        }
        return changed
    }

    /// When the departure moved the other side of this Mac's own branch into this hold, no conflict side is left on
    /// the original, yet the branch still stands for this Mac's side (Fable R1-2, Astra R1-1). Keep releases it to
    /// an ordinary open branch, shown here as elsewhere against the kept version, with its `conflict` reason.
    ///
    /// The kept version's covering vector dominates the branch as published, so a Mac that took the kept version
    /// first would ignore it as covered. Its content is therefore queued again as a kept branch under the same
    /// item, built after the kept version with a fresh counter on the branch's own vector: concurrent with the kept
    /// version everywhere, and newer than the branch where it already stands (Astra R1-1 = Fable R1-1, round 4).
    private func releaseOrphanedOwnBranch(_ tables: SyncTables, _ record: inout SyncItemRecord) throws {
        guard try tables.isOrphanedOwnBranch(record), let raw = record.payload.ownBranch,
              let branchID = SyncID(rawValue: raw), var branch = try tables.itemRecord(branchID),
              let own = try tables.ownBranchVersion(record), let content = try? SyncItemContent(own) else { return }
        branch.payload.createdHere = nil
        record.payload.ownBranch = nil
        if var state = record.payload.permission {
            state.add(.conflict(source: raw, cap: content.conflictCap))
            record.payload.permission = state
        }
        try tables.save(record)
        try tables.queueRepublish(&branch, origin: record, own: own)
    }

    /// Discard where the departure moved the other side of this Mac's own branch into this hold: resolved as Keep
    /// This Mac's, naming the held version and the branch, so the branch closes and its cleanup is queued.
    private func discardIntoOwnBranch(_ tables: SyncTables, _ held: SyncInboundItem, _ record: SyncItemRecord,
                                      rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        guard let raw = record.payload.ownBranch, let branchID = SyncID(rawValue: raw),
              let own = try tables.ownBranchVersion(record) else { throw SyncResolutionError.notReady }
        var mineVector = own.vector
        if let pending = try tables.pendingIntent(record.itemID)?.value.base?.vector() {
            mineVector = try mineVector.merged(with: pending)
        }
        let covering = SyncVersionReference(digest: version.digest, vector: try mineVector.merged(with: version.vector))
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .discard, covering: covering)
        if let id = record.credentialID {
            let source = version.digest.rawValue
            _ = try updateSyncPermission(tables.db, credentialID: id) { state in
                state.closeHold(source: source)
                state.remove(.withdrawn, source: source)
            }
        }
        guard let current = try tables.itemRecord(record.itemID) else { throw SyncResolutionError.notOpen }
        let sides = SyncConflictSides(record: current, source: version.digest.rawValue, other: SyncStoredVersion(held),
                                      otherVersion: version, theirs: try SyncTables.credential(of: version),
                                      mine: try tables.ownContent(current), mineVector: mineVector, branch: branchID,
                                      resolves: [version.digest, own.digest], isLocalOnly: false, isReady: true)
        var changed = try resolveSyncConflict(tables, sides, choice: .keepThisMacs, rows: rows)
        if let id = record.credentialID, !changed.contains(id) { changed.append(id) }
        return changed
    }

    /// The kept version's intent: the held content unchanged, Hidden while a Hide intent is outstanding, with a
    /// folded change's stricter permission and recycle state; or a deletion.
    private func keptIntent(_ record: SyncItemRecord, kept: BackupSnapshot.Credential?, base: SyncVersionReference,
                            folded: SyncIntentDecision?, state: SyncPermissionState?) throws -> SyncIntent {
        let decision = SyncIntentDecision(held: base.digest, permission: folded?.permission, recycledAt: folded?.recycledAt)
        guard let object = try kept?.keptHeld(folding: folded, state) else {
            return SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                              credentialID: record.credentialID, base: base, action: .delete, decision: decision)
        }
        return SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                          credentialID: record.credentialID, base: base, action: .update,
                          revision: try SyncObjectCoding.encode(object), permission: object.permission,
                          recycledAt: object.deletedAt.map { sharedDateFormatter.string(from: $0) }, decision: decision)
    }

    /// Queues the branch a Keep turns the waiting change into, under its new branch item.
    private func queueKeptBranch(_ tables: SyncTables, origin: SyncID, branch: SyncID, waiting: SyncIntent) throws {
        try tables.save(SyncItemRecord(itemID: branch, kind: .branch))
        var change = waiting
        if change.action == .create { change.action = .update }
        try tables.saveHeldPlan(SyncHeldPlan(originID: origin.rawValue, branchID: branch.rawValue, waiting: change))
    }

    /// Discard for a held credential version. Its content is this Mac's newest eligible content, chosen before a
    /// withdrawn version gives way to its fallback, so a second hold's content never stands in for it (Fable
    /// R1-1, Astra R1-2).
    func discardSyncHeld(_ tables: SyncTables, _ held: SyncInboundItem, rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        let source = version.digest.rawValue
        var record = try tables.itemRecord(version.itemID) ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        if try tables.isOrphanedOwnBranch(record) { return try discardIntoOwnBranch(tables, held, record, rows: rows) }
        let base = try tables.coveringBase([version], record: record)
        let discard = try syncDiscard(tables, of: version, on: record)
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .discard, covering: base)
        let withdrawn: Bool = try record.payload.applied?.version().digest == version.digest
        let local = discard.waiting.map {
            $0.decision ?? SyncIntentDecision(held: Data(), permission: $0.choosesPermission == true ? $0.permission : nil,
                                              recycledAt: $0.recycledAt)
        }
        if withdrawn {
            // The withdrawn version is no longer this Mac's: its eligible fallback, if any, is again.
            record.payload.applied = try tables.eligibleFallback(record)
            record.payload.fallback = nil
            try tables.save(record)
        }
        let tombstone = try publishDiscard(tables, record: &record, base: base, discard)
        var changed: [String] = []
        var state = record.payload.permission
        state?.closeHold(source: source)
        state?.remove(.withdrawn, source: source)
        if let id = record.credentialID, try CredentialRecord.exists(tables.db, key: id) {
            if tombstone {
                if try recycleForDiscard(tables, credentialID: id, now: rows.now) { changed.append(id) }
                // With no eligible version to return to, the discarded version's permission does not stay either.
                if withdrawn {
                    state?.applyRestriction(permission: .ask, allowRemote: rows.allowRemote)
                    record.payload.restrictedBy = nil
                }
            } else {
                // Live content again: the deletion marker of a withdrawn deletion goes (Astra R1-3).
                record.payload.deleted = nil
                if let content = try SyncTables.fallbackContent(record), var row = rows.other {
                    try writeFallbackRow(tables, &row, id: id, content: content, original: record, local: local,
                                         state: &state, rows: rows)
                    changed.append(id)
                }
            }
            if let state {
                record.payload.permission = state
                try tables.save(record)
                _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = state }
                if !changed.contains(id) { changed.append(id) }
            }
        } else if let state {
            record.payload.permission = state
            try tables.save(record)
        }
        return changed
    }

    /// A withdrawn credential's row returns to its fallback's content. A waiting change of the permission or
    /// recycle state stays here: the base keeps the person's choice and the row its recycle.
    private func writeFallbackRow(_ tables: SyncTables, _ row: inout CredentialRecord, id: String,
                                  content: BackupSnapshot.Credential, original: SyncItemRecord, local: SyncIntentDecision?,
                                  state: inout SyncPermissionState?, rows: SyncResolutionRows) throws {
        if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db),
           holder.id != id {
            throw VaultError.credentialNameConflict(content.name)
        }
        let previous = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential)
        // The fallback's permission, which only a permission the person chose makes stricter (Fable R1-1).
        state?.applyVersion(permission: content.permission, allowRemote: rows.allowRemote)
        if let chosen = local?.permission, let base = state?.base { state?.base = .strictest(base, [chosen]) }
        row.id = id
        row.permission = (state?.effective ?? content.permission).rawValue
        var limits = SyncRowLimits(deletedAt: row.deletedAt ?? local?.recycledAt, expiresAt: row.expiresAt)
        limits = try tables.foldingOpenDecisions(of: original, into: limits, now: rows.now)
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try recycleClock(tables, &row, previous: previous, now: rows.now)
        try credentialForPersistence(row).update(tables.db)
    }

    /// Keep or Discard for a held branch, resolved as the preparation mapped it against this Mac's version of the
    /// original, naming both digests. The resolution's base takes in this Mac's pending covering base, so no
    /// earlier decision's counter is lost (Astra R2-3). The branch record carries the held version, closed here,
    /// so the resolution plan publishes its cleanup once the resolution is confirmed (Astra R1-6).
    func decideSyncHeldBranch(_ tables: SyncTables, _ held: SyncInboundItem, choice: SyncHoldChoice,
                              prepared: SyncHoldPreparation, rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        let original = try version.originID.flatMap { try tables.itemRecord($0) }
        guard let origin = original, origin.kind == .credential, let own = try tables.branchCounterpart(of: origin),
              let ownDigest = SyncDigest(rawValue: own.digest), let resolution = prepared.resolution else {
            return try closeSyncHeldBranch(tables, version, original: original, choice: choice)
        }
        let originID = origin.itemID
        var mineVector = try own.vector()
        if let pending = try tables.pendingIntent(originID)?.value.base?.vector() {
            mineVector = try mineVector.merged(with: pending)
        }
        let base = SyncVersionReference(digest: version.digest, vector: try mineVector.merged(with: version.vector))
        try tables.decideHeld(itemID: version.itemID, digest: version.digest,
                              decision: choice == .keep ? .keep : .discard, covering: base)
        // The hold no longer limits the original, so the resolution sees only what else is open.
        if let id = origin.credentialID {
            _ = try updateSyncPermission(tables.db, credentialID: id) { $0.closeHold(source: version.digest.rawValue) }
        }
        var branch = try tables.itemRecord(version.itemID) ?? SyncItemRecord(itemID: version.itemID, kind: .branch)
        branch.payload.applied = SyncStoredVersion(held)
        branch.payload.closed = true
        branch.payload.withdrawn = nil
        try tables.retirePublications(ofClosed: &branch, keepingBuilt: true)
        guard let current = try tables.itemRecord(originID) else { throw SyncResolutionError.notOpen }
        let sides = SyncConflictSides(record: current, source: version.itemID.rawValue, other: SyncStoredVersion(held),
                                      otherVersion: version, theirs: try SyncTables.credential(of: version),
                                      mine: try tables.ownContent(current), mineVector: mineVector, branch: version.itemID,
                                      resolves: [ownDigest, version.digest], isLocalOnly: false, isReady: true)
        var changed = try resolveSyncConflict(tables, sides, choice: resolution, rows: rows)
        if let id = origin.credentialID, !changed.contains(id) { changed.append(id) }
        return changed
    }

    /// Discard of a held branch of which this Mac has no version of the original. While it is in a library, the original may
    /// still come, and the decision waits. Without one it never does, so the held version is only marked decided.
    private func closeSyncHeldBranch(_ tables: SyncTables, _ version: SyncItemVersion, original: SyncItemRecord?,
                                     choice: SyncHoldChoice) throws -> [String] {
        guard choice == .discard, try !tables.isBound() else { throw SyncResolutionError.notReady }
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .discard)
        guard let id = original?.credentialID else { return [] }
        let change = try updateSyncPermission(tables.db, credentialID: id) { $0.closeHold(source: version.digest.rawValue) }
        return change == nil ? [] : [id]
    }

    /// Discard of a held cleanup tombstone: decided against its branch record only. The branch stays as it is
    /// here, decided by its own resolution, and nothing is published over the original (Astra R1-1).
    func discardSyncHeldCleanup(_ tables: SyncTables, _ held: SyncInboundItem) throws -> [String] {
        let version = held.version
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .discard)
        guard let originID = version.originID, let id = try tables.itemRecord(originID)?.credentialID else { return [] }
        let change = try updateSyncPermission(tables.db, credentialID: id) { $0.closeHold(source: version.digest.rawValue) }
        // The hold may have been the last decision (#467 Astra R1-2 = Fable R1-5).
        try tables.fulfillHideIntentIfCurrent(originID)
        return change == nil ? [] : [id]
    }
}

extension SyncTables {
    /// The applied version's credential content after a withdrawn version gave way to its fallback.
    static func fallbackContent(_ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        guard let applied = record.payload.applied else { return nil }
        return try credential(of: try applied.version())
    }

    /// Whether this Mac's waiting send is content a Keep decided and CloudKit has not confirmed yet: a hold's kept
    /// version, or a collision kept under its own name. Discard of a withdrawn version publishes it, and the row stays
    /// as that Keep wrote it (R4 Fable R2-1).
    func waitsWithKeptContent(_ record: SyncItemRecord) throws -> Bool {
        guard let decision = try waitingSend(record)?.decision, let digest = SyncDigest(rawValue: decision.held) else {
            return false
        }
        return try heldRow(itemID: record.itemID, digest: digest)?.arrival.decision == .keep
    }

    /// Whether this Mac's own branch still stands for its side of a conflict on `record` that has no conflict side
    /// left: the departure moved that side into a hold.
    func isOrphanedOwnBranch(_ record: SyncItemRecord) throws -> Bool {
        try hasOpenOwnBranch(record) && (record.payload.conflicts ?? []).isEmpty
    }

    /// The `conflict` cap of the branch a waiting change becomes: its permission, or none for a deletion.
    func waitingCap(_ intent: SyncIntent) throws -> CredentialPermission {
        guard intent.action != .delete else { return .allowed }
        if let permission = intent.permission { return permission }
        return try intent.revision.map { try SyncObjectCoding.storedCredential($0).permission } ?? .allowed
    }

    /// The recycle state and expiry a change of this Mac's imposes: its recycle and its revision's expiry; a
    /// deletion, as a tombstone does, a recycle at `now` (Astra R1-9).
    func intentLimits(_ intent: SyncIntent, now: Date) throws -> SyncRowLimits {
        if intent.action == .delete { return SyncItemContent.tombstone.limits(now: now) }
        let expiry = try intent.revision.map { try SyncObjectCoding.storedCredential($0) }?.expiresAt
        return SyncRowLimits(deletedAt: intent.recycledAt, expiresAt: expiry.map { sharedDateFormatter.string(from: $0) })
    }
}
