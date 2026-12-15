import AskKeyDevices
import Foundation
import GRDB

/// Withdrawal and covered holds (credential-sync spec → Receiving, step 2; Holds).
///
/// - **Withdrawal.** A Remove, or the Rotate that lists a Leave, adds the `withdrawn` reason to every credential
///   whose applied version the departing admission wrote and that is not eligible: that version is held, as an
///   arrival from an ended admission is, with an undecided hold and the reason, Hidden, until the person keeps or
///   discards it. A fallback that is no longer eligible is dropped, so Discard never returns to it.
/// - **Covered holds.** Any eligible version this Mac accepts (applied, kept as a conflict side or a branch, a
///   cleanup, or its own version confirmed) that dominates a held one closes that hold as decided, whatever the
///   arrival order, for credentials, groups and branches alike, removing `withdrawn` and releasing the sends
///   waiting on it. A version arriving after one that covers it is ignored as covered, never held.
extension Vault {
    /// Withdraws, under the background exclusive change and in one transaction, what the chain view in `context`
    /// no longer makes eligible; the receiver calls it after a Remove or the Rotate that lists a Leave. Every
    /// credential it hides is revalidated. Replayed, it finds the same versions held and changes nothing.
    /// Returns the withdrawn versions' digests.
    @discardableResult
    package func withdrawSyncVersions(context: SyncApplyContext) throws -> [SyncDigest] {
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        var withdrawn: [SyncDigest] = []
        _ = try applySyncStep(context: context) { store, db, environment in
            guard let tables = try store.syncTables(in: db) else { throw SyncStorageError.unavailable }
            var changed = Set<String>()
            for var record in try tables.itemRecords(kind: .credential) {
                if let fallback = record.payload.fallback,
                   case .held = environment.eligibility.verdict(for: try fallback.version(), wrapEpoch: fallback.wrapEpoch) {
                    record.payload.fallback = nil
                    try tables.save(record)
                }
                guard let applied = record.payload.applied else { continue }
                let version = try applied.version()
                guard case .held = environment.eligibility.verdict(for: version, wrapEpoch: applied.wrapEpoch) else {
                    continue
                }
                let existing = try tables.heldRow(itemID: version.itemID, digest: version.digest)
                if existing?.arrival.decided == true { continue }
                if existing?.reason != .endedAdmission {
                    try tables.hold(SyncInboundItem(version: version, wrapEpoch: applied.wrapEpoch,
                                                    systemFields: applied.systemFields), reason: .endedAdmission)
                }
                withdrawn.append(version.digest)
                guard let id = record.credentialID else { continue }
                let source = version.digest.rawValue
                let change = try store.updateSyncPermission(db, credentialID: id) { state in
                    state.openHold(source: source)
                    state.add(.withdrawn(source: source))
                }
                if change?.changed == true { changed.insert(id) }
            }
            return SyncApplyStep(outcomes: [], changed: changed, groupsChanged: false)
        }
        return withdrawn
    }
}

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

extension SyncApplyTransaction {
    /// Before classifying: a held arrival offered again takes a newer wrap epoch and system fields (#457 Fable
    /// R1-6).
    func refreshHeldWrapping() throws {
        try tables.refreshHeldWrapping(item)
    }

    /// After the route: an eligible version accepted here closes the holds it covers; a newer-format hold this
    /// reader now understands goes once its version is processed (#455 Fable R2-2), and a record set aside under
    /// this name is not any more once a version under it opens and verifies.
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
        let waits: [SyncApplyOutcome] = [.staged, .restricted, .awaitingOrigin, .newer, .setAside]
        if !waits.contains(outcome), let held = try tables.heldRow(itemID: version.itemID, digest: version.digest),
           held.reason == .newerFormat {
            try tables.deleteHeld(itemID: version.itemID, digest: version.digest)
        }
        if outcome != .setAside { try tables.deleteSetAside(SyncRecordName.item(version.itemID).text) }
    }
}
