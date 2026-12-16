import AskKeyDevices
import Foundation
import GRDB

/// Covered holds (credential-sync spec → Holds). Any eligible version this Mac accepts (applied, kept as a
/// conflict side or a branch, a cleanup, or its own version confirmed) that dominates a held one closes that hold
/// as decided, whatever the arrival order, for credentials, groups and branches alike, removing `withdrawn` and
/// releasing the sends waiting on it. A version arriving after one that covers it is ignored as covered, never
/// held, and the same accepted versions count, conflict sides included, here and at a departure (Astra R1-5,
/// R1-8). Withdrawal is in `HeldWithdrawal.swift`.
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
    let intent: SyncQueued<SyncIntent>
    let credentialID: String?
    let deletedAt: String?
    let clock: String?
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
        guard let intent = try tables.pendingIntent(record.itemID)?.value, try isWithdrawnPermissionChange(intent),
              let base = try intent.base?.vector() else { return false }
        return version.vector.compare(base) == .dominates
    }

    /// A pending change of only the permission or recycle state whose base is a version held from an ended
    /// admission.
    func isWithdrawnPermissionChange(_ intent: SyncIntent) throws -> Bool {
        guard intent.revision == nil, intent.action == .update, intent.resolves == nil, let base = intent.base,
              let digest = SyncDigest(rawValue: base.digest) else { return false }
        return try tables.heldRow(itemID: version.itemID, digest: digest)?.reason == .endedAdmission
    }

    /// The change `coversWithdrawnPermissionChange` lets the arrival apply over, read before it applies.
    func localChangeOverWithdrawal(_ route: SyncApplyRoute) throws -> SyncLocalChangeOverWithdrawal? {
        guard case .dominate(let found) = route, let record = found, try coversWithdrawnPermissionChange(record),
              let queued = try tables.pendingIntent(record.itemID) else { return nil }
        let id = record.credentialID
        return SyncLocalChangeOverWithdrawal(intent: queued, credentialID: id,
                                             deletedAt: try id.flatMap { try currentRow($0) }?.deletedAt,
                                             clock: try id.flatMap { try tables.recycleClock(credentialID: $0) })
    }

    /// After the covering version applied. A deletion retires the change, whose state (the base and any Hide
    /// intent) stays for a restore (Astra R2-4). Otherwise the change moves onto the version: the published
    /// permission is the base again, a recycle is kept, and an unrecycled change takes the version's recycle, so the
    /// row and what is published agree, and a recycle this Mac made keeps its time and clock (Astra R1-3).
    mutating func moveLocalChange(_ local: SyncLocalChangeOverWithdrawal) throws {
        guard version.contentFormat != SyncItemVersion.tombstoneFormat else {
            try tables.deleteOutbound(sequence: local.intent.sequence)
            return
        }
        var intent = local.intent.value
        intent.base = SyncVersionReference(version)
        if intent.recycledAt == nil { intent.recycledAt = arrival.content.limits(now: environment.now).deletedAt }
        // Only a permission the person chose stays, and only to make the version's stricter; one a recycle carried
        // came from the withdrawn version and goes (Fable R1-1).
        let chosen = intent.choosesPermission == true ? intent.permission : nil
        intent.permission = chosen.map { CredentialPermission.strictest(arrival.content.permission ?? $0, [$0]) }
        try tables.saveIntent(intent)
        guard let id = local.credentialID, var record = try tables.itemRecord(version.itemID) else { return }
        if let chosen { try updatePermission(id) { $0.base = .strictest($0.base, [chosen]) } }
        // A covering side the departure found stored applies here: it is no conflict side any more.
        if let index = try record.payload.conflicts?.firstIndex(where: { try $0.version().digest == version.digest }) {
            record.payload.conflicts?.remove(at: index)
            if record.payload.conflicts?.isEmpty == true { record.payload.conflicts = nil }
            try tables.save(record)
            let source = version.digest.rawValue
            try updatePermission(id) { $0.remove(.conflict, source: source) }
        }
        try recomputeLimits(id, original: record)
        guard let deletedAt = local.deletedAt, try currentRow(id)?.deletedAt == deletedAt else { return }
        if let clock = local.clock {
            try tables.save(.recycle, [id, clock], payload: Data())
        } else {
            try tables.deleteRecycleClocks(credentialIDs: [id])
        }
    }

    /// After the route: an eligible version accepted here closes the holds it covers; a value a departed Mac could
    /// read joins Credentials to Change in the same transaction (Astra R1-11); a newer-format hold this reader now
    /// understands goes once its version is processed (#455 Fable R2-2), and a record set aside under this name is
    /// not any more once a version fetched under it opens and verifies.
    mutating func settleHolds(after outcome: SyncApplyOutcome) throws {
        switch outcome {
        case .applied, .conflict, .closedBranch:
            for (id, source) in try tables.closeCoveredHolds(by: version) {
                try updatePermission(id) { state in
                    state.closeHold(source: source)
                    state.remove(.withdrawn, source: source)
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
