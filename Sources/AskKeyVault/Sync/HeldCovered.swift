import AskKeyDevices
import Foundation
import GRDB

/// Covered holds (credential-sync spec → Holds). Any eligible version this Mac accepts (applied, kept as a
/// conflict side or a branch, a cleanup, or its own version confirmed) that dominates a held one closes that hold
/// as decided, whatever the arrival order, for credentials, groups and branches alike, removing `withdrawn` and
/// releasing the sends waiting on it. So does one it drops because the credential was deleted here for good: the
/// other Macs apply it, and a choice made here would reopen what it decided (#477 Fable R1-1). A version arriving
/// after one that covers it is ignored as covered, never held, and the same accepted versions count, conflict
/// sides included, here and at a departure (Astra R1-5, R1-8). Withdrawal is in `HeldWithdrawal.swift`.
extension SyncTables {
    /// Marks decided, as covered, every undecided hold from an ended admission that `accepted` dominates: a held
    /// version of its own record and, for an original's version, a held branch of that original. Returns, for
    /// each hold a credential carries, that credential and the hold's source.
    func closeCoveredHolds(by accepted: SyncItemVersion) throws -> [(credentialID: String, source: Data)] {
        var closed: [(credentialID: String, source: Data)] = []
        for row in try heldRows(reason: .endedAdmission) where !row.arrival.decided {
            let held = try row.version
            let sameRecord: Bool = held.itemID == accepted.itemID
            let branchOfOriginal: Bool = accepted.kind != .branch && held.originID == accepted.itemID
            guard sameRecord || branchOfOriginal, accepted.vector.compare(held.vector) == .dominates else { continue }
            try decideHeld(itemID: held.itemID, digest: held.digest, decision: .covered,
                           covering: SyncVersionReference(accepted))
            let carrier = held.kind == .branch ? held.originID : held.itemID
            if let carrier, let id = try itemRecord(carrier)?.credentialID {
                closed.append((credentialID: id, source: held.digest.rawValue))
            }
        }
        return closed
    }
}

extension VaultStore {
    /// Closes the holds this Mac's own confirmed version covers; returns the credentials whose row changed.
    func closeCoveredSyncHolds(_ tables: SyncTables, by version: SyncItemVersion) throws -> [String] {
        var changed: [String] = []
        for (id, source) in try tables.closeCoveredHolds(by: version) {
            let change = try updateSyncPermission(tables.db, credentialID: id) { state in
                state.closeHold(source: source)
                state.remove(.withdrawn, source: source)
            }
            if change?.changed == true, !changed.contains(id) { changed.append(id) }
        }
        return changed
    }
}

/// This Mac's unsent change of only the permission or recycle state, made over a withdrawn version, with the row's
/// recycle state and clock from before a covering version applies over it.
struct SyncLocalChangeOverWithdrawal {
    let change: SyncWithdrawnChange
    let credentialID: String?
    let deletedAt: String?
    let clock: String?
}

/// This Mac's unsent change of only the permission or recycle state made over a withdrawn version, as one intent on
/// that version.
struct SyncWithdrawnChange {
    let intent: SyncIntent
    /// Its pending intent's row, if any of it is one.
    let pending: Int64?
    /// The row of a version built here that carries some or all of it.
    let built: Int64?
}

extension SyncTables {
    /// This Mac's unsent change of only the permission or recycle state made over a version held from an ended
    /// admission: its pending intent, a version built here from such a change before the departure and not
    /// confirmed, taken as the change it is, on that held version (R4 Astra R1-2 = Fable R1-4), or both as one,
    /// when the intent was made on that built version (#466 Astra R1-3 = Fable R2-2). Nil otherwise.
    func withdrawnPermissionChange(_ record: SyncItemRecord) throws -> SyncWithdrawnChange? {
        let built = try builtOverWithdrawal(record)
        let pending = try pendingIntent(record.itemID)
        if let intent = pending?.value {
            guard intent.revision == nil, intent.action == .update, intent.resolves == nil, let base = intent.base,
                  let digest = SyncDigest(rawValue: base.digest) else { return nil }
            let onBuilt: Bool = built?.version.digest == digest
            guard try onBuilt || heldRow(itemID: record.itemID, digest: digest)?.reason == .endedAdmission else { return nil }
        }
        guard let built else {
            return pending.map { SyncWithdrawnChange(intent: $0.value, pending: $0.sequence, built: nil) }
        }
        guard var intent = try waitingSend(record) else { return nil }
        intent.base = SyncVersionReference(built.applied)
        return SyncWithdrawnChange(intent: intent, pending: pending?.sequence, built: built.sequence)
    }

    /// The version built here from a change of only the permission or recycle state over the applied version, which
    /// is held from an ended admission.
    private func builtOverWithdrawal(_ record: SyncItemRecord) throws
        -> (sequence: Int64, version: SyncItemVersion, applied: SyncItemVersion)? {
        guard let queued = try builtVersion(record.itemID), queued.value.restrictionOnly || queued.value.withoutRevision == true,
              let applied = try record.payload.applied?.version(), try isHeldFromEndedAdmission(applied) else { return nil }
        let built = try queued.value.version()
        guard built.resolves.isEmpty, built.vector.compare(applied.vector) == .dominates,
              case .credential? = try? SyncItemContent(built) else { return nil }
        return (queued.sequence, built, applied)
    }

    /// Opens again each hold that `version`, a conflict side of `record` until it became a name collision, had
    /// covered: a collision is no version accepted here, so nothing covers the held one any more, unless another
    /// version accepted here does, which then covers it. Returns the reopened holds' versions (#466 Fable R2-1 with
    /// Astra R1-2).
    func reopenHolds(coveredBy version: SyncItemVersion, on record: SyncItemRecord,
                     eligibility: SyncEligibility) throws -> [SyncItemVersion] {
        var reopened: [SyncItemVersion] = []
        for row in try heldRows(reason: .endedAdmission) where row.arrival.decision == .covered {
            let held = try row.version
            // One an earlier side covered counts too, once this one took that side's place.
            guard held.itemID == record.itemID || held.originID == record.itemID,
                  let covering = try row.arrival.covering?.vector(),
                  [.equal, .dominates].contains(version.vector.compare(covering)) else { continue }
            var other = try coveringConflictSide(record, of: held, eligibility: eligibility)
            if held.kind == .branch {
                let branch = try itemRecord(held.itemID)
                if branch?.payload.closed == true { continue }
                if other == nil { other = try coveringOwnVersion(record, of: held, eligibility: eligibility) }
                if other == nil { other = try coveringOwnVersion(branch, of: held, eligibility: eligibility) }
            } else if other == nil {
                // A version built here may be this Mac's change over the withdrawn content itself.
                other = try coveringOwnVersion(record, of: held, eligibility: eligibility, countingBuilt: false)
            }
            if let other {
                try decideHeld(itemID: held.itemID, digest: held.digest, decision: .covered,
                               covering: SyncVersionReference(other))
                continue
            }
            var open = row
            open.arrival.decided = false
            open.arrival.decision = nil
            open.arrival.covering = nil
            try saveHeld(open)
            reopened.append(held)
        }
        return reopened
    }

    /// The covering moves still due (R4 Fable R1-3 = Astra R1-3): for each credential whose unsent change of only
    /// the permission or recycle state was made over a held version, every stored conflict side, still eligible,
    /// that dominates that version. Offered again, each applies and the change moves onto it. They are derived from
    /// stored state, so a replayed withdrawal, or a thaw, finds what an interruption or a freeze left.
    func coveringMoves(eligibility: SyncEligibility) throws -> [SyncInboundItem] {
        var offers: [SyncInboundItem] = []
        for record in try readableRecords(kind: .credential) {
            guard let conflicts = record.payload.conflicts, !conflicts.isEmpty,
                  let base = try withdrawnPermissionChange(record)?.intent.base?.vector() else { continue }
            for stored in conflicts {
                let side = try stored.version()
                guard side.vector.compare(base) == .dominates,
                      case .eligible = eligibility.verdict(for: side, wrapEpoch: stored.wrapEpoch) else { continue }
                offers.append(SyncInboundItem(version: side, wrapEpoch: stored.wrapEpoch, systemFields: stored.systemFields))
            }
        }
        return offers
    }
}

extension SyncApplyTransaction {
    /// Before classifying: a held arrival offered again takes a newer wrap epoch and system fields (#457 Fable
    /// R1-6).
    func refreshHeldWrapping() throws {
        try tables.refreshHeldWrapping(item)
    }

    /// Whether a conflict side this Mac accepted on `record`, still eligible, dominates this held arrival: it is
    /// covered, as one the applied version dominates is, so either arrival order ends the same (Astra R1-5).
    func isCoveredByConflictSide(_ record: SyncItemRecord?) throws -> Bool {
        try tables.coveringConflictSide(record, of: version, eligibility: environment.eligibility) != nil
    }

    /// Whether this Mac's only unsent change of `record` is of the permission or recycle state, made over a
    /// withdrawn version the arrival dominates. That change carries no content of this Mac's: the arrival
    /// applies, and the change moves onto it, so withdrawn content never reaches a branch (Astra R2-1).
    func coversWithdrawnPermissionChange(_ record: SyncItemRecord) throws -> Bool {
        guard let base = try tables.withdrawnPermissionChange(record)?.intent.base?.vector() else { return false }
        return version.vector.compare(base) == .dominates
    }

    /// The change `coversWithdrawnPermissionChange` lets the arrival apply over, read before it applies.
    func localChangeOverWithdrawal(_ route: SyncApplyRoute) throws -> SyncLocalChangeOverWithdrawal? {
        guard case .dominate(let found) = route, let record = found, try coversWithdrawnPermissionChange(record),
              var change = try tables.withdrawnPermissionChange(record) else { return nil }
        // An arrival that already dominates the built change took it in: it retires the change, which is not queued
        // again, and only a change made after it moves (#466 Fable R1-3 = Astra R1-1).
        if change.built != nil, let built = try tables.builtVersion(record.itemID)?.value.version(),
           version.vector.compare(built.vector) == .dominates {
            guard let pending = try tables.pendingIntent(record.itemID) else { return nil }
            change = SyncWithdrawnChange(intent: pending.value, pending: pending.sequence, built: nil)
        }
        let id = record.credentialID
        return SyncLocalChangeOverWithdrawal(change: change, credentialID: id,
                                             deletedAt: try id.flatMap { try currentRow($0) }?.deletedAt,
                                             clock: try id.flatMap { try tables.recycleClock(credentialID: $0) })
    }

    /// After the covering version applied. A deletion retires the change, whose state (the base and any Hide
    /// intent) stays for a restore (Astra R2-4). Otherwise the change moves onto the version: the published
    /// permission is the base again, a recycle is kept, and an unrecycled change takes the version's recycle, so the
    /// row and what is published agree, and a recycle this Mac made keeps its time and clock (Astra R1-3).
    mutating func moveLocalChange(_ local: SyncLocalChangeOverWithdrawal) throws {
        // A version built from the change goes back to being the change, a pending intent on the covering version.
        if let built = local.change.built { try tables.deleteOutbound(sequence: built) }
        guard version.contentFormat != SyncItemVersion.tombstoneFormat else {
            if let pending = local.change.pending { try tables.deleteOutbound(sequence: pending) }
            return
        }
        var intent = local.change.intent
        intent.base = SyncVersionReference(version)
        if intent.recycledAt == nil { intent.recycledAt = arrival.content.limits(now: environment.now).deletedAt }
        // Only a permission the person chose stays, and only to make the version's stricter; one a recycle carried
        // came from the withdrawn version and gives way to the arrival's (Fable R1-1). Either carries Hidden while a
        // Hide is outstanding, whose own version the arrival may have taken in and undone (#477 Neon R1-1).
        let chosen = intent.choosesPermission == true ? intent.permission : nil
        let record = try tables.itemRecord(version.itemID), state = record?.payload.permission
        let permission = chosen.map { CredentialPermission.strictest(arrival.content.permission ?? $0, [$0]) }
            ?? arrival.content.permission
        intent.permission = permission.map { state?.publishing($0) ?? $0 }
        try tables.saveIntent(intent)
        guard let id = local.credentialID, let record else { return }
        if let chosen { try updatePermission(id) { $0.base = .strictest($0.base, [chosen]) } }
        try recomputeLimits(id, original: record)
        guard let deletedAt = local.deletedAt, try currentRow(id)?.deletedAt == deletedAt else { return }
        if let clock = local.clock {
            try tables.save(.recycle, [id, clock], payload: Data())
        } else {
            try tables.deleteRecycleClocks(credentialIDs: [id])
        }
    }

    /// After the route: an eligible version accepted here, or dropped for a credential deleted here for good,
    /// closes the holds it covers, and when that closes the last decision a Hide intent whose Hidden version is
    /// current is fulfilled; a value a departed Mac could read joins Credentials to Change in the same transaction
    /// (Astra R1-11); a newer-format hold this reader now understands goes once its version is processed (#455
    /// Fable R2-2), and a record set aside under this name is not any more once a version fetched under it opens
    /// and verifies.
    mutating func settleHolds(after outcome: SyncApplyOutcome) throws {
        switch outcome {
        case .applied, .conflict, .closedBranch, .deletedHere:
            for (id, source) in try tables.closeCoveredHolds(by: version) {
                try updatePermission(id) { state in
                    state.closeHold(source: source)
                    state.remove(.withdrawn, source: source)
                }
                // A covered hold may have been the last decision, as a cleanup's branch may (#455 Astra R1-3). One a
                // cleanup covers waits for the original's applied version to dominate it, as the cleanup's branch does.
                guard let record = try tables.itemRecord(credentialID: id) else { continue }
                if outcome == .closedBranch {
                    let held = try SyncDigest(rawValue: source).flatMap { try tables.heldRow(itemID: version.itemID, digest: $0) }
                    try awaitResolution(of: record, branchVersion: try held?.version)
                } else {
                    try tables.fulfillHideIntentIfCurrent(record.itemID)
                }
            }
        default:
            break
        }
        let stored: [SyncApplyOutcome] = [.applied, .conflict, .held, .collision]
        if stored.contains(outcome) {
            try tables.recordExposureValues(of: version, exposures: environment.eligibility.state.exposures)
        }
        let waits: [SyncApplyOutcome] = [.staged, .restricted, .awaitingOrigin, .newer, .setAside]
        if !waits.contains(outcome), let held = try tables.heldRow(itemID: version.itemID, digest: version.digest),
           held.reason == .newerFormat {
            try tables.deleteHeld(itemID: version.itemID, digest: version.digest)
        }
        // Only the record just fetched under the name replaces a set-aside one; a local re-offer never does (F R1-3).
        if outcome != .setAside, !environment.isLocalReoffer {
            try tables.deleteSetAside(SyncRecordName.item(version.itemID).text)
        }
    }
}
