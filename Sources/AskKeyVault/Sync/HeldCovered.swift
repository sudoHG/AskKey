import AskKeyDevices
import Foundation
import GRDB

/// Withdrawal and covered holds (credential-sync spec → Receiving, step 2; Holds).
///
/// - **Withdrawal.** A Remove, or the Rotate that lists a Leave, adds the `withdrawn` reason to every credential
///   whose applied version the departing admission wrote and that is not eligible: that version is held, as an
///   arrival from an ended admission is, with an undecided hold and the reason, Hidden, until the person keeps or
///   discards it. A fallback that is no longer eligible is dropped, so Discard never returns to it. An applied
///   branch it wrote is held too and its restrictions leave its original, since a held branch's never apply; an
///   applied group returns to its eligible fallback, or to none, and its automatic Discard follows at the next
///   build (Astra R2-4).
/// - **Covered holds.** Any eligible version this Mac accepts (applied, kept as a conflict side or a branch, a
///   cleanup, or its own version confirmed) that dominates a held one closes that hold as decided, whatever the
///   arrival order, for credentials, groups and branches alike, removing `withdrawn` and releasing the sends
///   waiting on it. A version arriving after one that covers it is ignored as covered, never held, and the same
///   accepted versions count, conflict sides included (Astra R1-5).
extension Vault {
    /// Withdraws, under the background exclusive change and in one transaction, what the chain view in `context`
    /// no longer makes eligible; the receiver calls it at the chain step, after a Remove or the Rotate that lists a
    /// Leave and before the fetch's items apply. It records Credentials to Change for every departure first, while
    /// the versions current at the departure are still current here (Fable R1-5). Every credential it restricts
    /// is revalidated. Replayed, it finds the same versions held and changes nothing. Returns the withdrawn
    /// versions' digests.
    @discardableResult
    package func withdrawSyncVersions(context: SyncApplyContext) throws -> [SyncDigest] {
        guard try isSyncStorageAvailable else { throw SyncStorageError.unavailable }
        var withdrawn: [SyncDigest] = []
        _ = try applySyncStep(context: context) { store, db, environment in
            guard let tables = try store.syncTables(in: db) else { throw SyncStorageError.unavailable }
            for exposure in environment.eligibility.state.exposures { try tables.recordExposure(exposure) }
            var changed = Set<String>()
            var groupsChanged = false
            for record in try tables.itemRecords(kind: .credential) {
                if let digest = try store.withdrawCredential(tables, record, environment: environment, changed: &changed) {
                    withdrawn.append(digest)
                }
            }
            for record in try tables.itemRecords(kind: .branch) {
                if let digest = try store.withdrawBranch(tables, record, environment: environment, changed: &changed) {
                    withdrawn.append(digest)
                }
            }
            for record in try tables.itemRecords(kind: .group) {
                if let digest = try store.withdrawGroup(tables, record, environment: environment,
                                                        groupsChanged: &groupsChanged) {
                    withdrawn.append(digest)
                }
            }
            return SyncApplyStep(outcomes: [], changed: changed, groupsChanged: groupsChanged)
        }
        return withdrawn
    }
}

extension VaultStore {
    /// The record's applied version when the chain view no longer makes it eligible, held from an ended admission
    /// here; nil when it is eligible, or already decided.
    private func withdrawnVersion(_ tables: SyncTables, _ record: SyncItemRecord,
                                  environment: SyncApplyEnvironment) throws -> SyncItemVersion? {
        guard let applied = record.payload.applied else { return nil }
        let version = try applied.version()
        guard case .held = environment.eligibility.verdict(for: version, wrapEpoch: applied.wrapEpoch) else { return nil }
        let existing = try tables.heldRow(itemID: version.itemID, digest: version.digest)
        if existing?.arrival.decided == true { return nil }
        if existing?.reason != .endedAdmission {
            try tables.hold(SyncInboundItem(version: version, wrapEpoch: applied.wrapEpoch, systemFields: applied.systemFields),
                            reason: .endedAdmission)
        }
        return version
    }

    /// Drops a fallback the chain view no longer makes eligible.
    private func dropIneligibleFallback(_ tables: SyncTables, _ record: inout SyncItemRecord,
                                        environment: SyncApplyEnvironment) throws {
        guard let fallback = record.payload.fallback,
              case .held = environment.eligibility.verdict(for: try fallback.version(), wrapEpoch: fallback.wrapEpoch)
        else { return }
        record.payload.fallback = nil
        try tables.save(record)
    }

    fileprivate func withdrawCredential(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                        changed: inout Set<String>) throws -> SyncDigest? {
        var record = record
        try dropIneligibleFallback(tables, &record, environment: environment)
        guard let version = try withdrawnVersion(tables, record, environment: environment) else { return nil }
        guard let id = record.credentialID else { return version.digest }
        let source = version.digest.rawValue
        let change = try updateSyncPermission(tables.db, credentialID: id) { state in
            state.openHold(source: source)
            state.add(.withdrawn(source: source))
        }
        if change?.changed == true { changed.insert(id) }
        return version.digest
    }

    /// An open branch from the departing admission: held, closed here so it is no conflict, its `conflict` reason
    /// lifted from its original's credential and its recycle and shorter expiry taken out of that row.
    fileprivate func withdrawBranch(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                    changed: inout Set<String>) throws -> SyncDigest? {
        guard record.payload.closed != true, record.payload.createdHere != true,
              let version = try withdrawnVersion(tables, record, environment: environment) else { return nil }
        var branch = record
        branch.payload.closed = true
        try tables.save(branch)
        guard let originID = version.originID, let origin = try tables.itemRecord(originID),
              let id = origin.credentialID else { return version.digest }
        let source = record.itemID.rawValue, held = version.digest.rawValue
        let change = try updateSyncPermission(tables.db, credentialID: id) { state in
            state.remove(.conflict, source: source)
            state.openHold(source: held)
        }
        if change?.changed == true { changed.insert(id) }
        if let own = try tables.ownCredentialObject(origin) {
            try writeLimits(tables, id, of: own, original: origin, now: environment.now)
            changed.insert(id)
        }
        return version.digest
    }

    /// An applied group from the departing admission returns to its eligible fallback, or to none, in the stored
    /// group list too; its automatic Discard publishes that at the next build (`HeldBuild.swift`).
    fileprivate func withdrawGroup(_ tables: SyncTables, _ record: SyncItemRecord, environment: SyncApplyEnvironment,
                                   groupsChanged: inout Bool) throws -> SyncDigest? {
        var record = record
        try dropIneligibleFallback(tables, &record, environment: environment)
        let before = try tables.groupNames(record)
        guard let version = try withdrawnVersion(tables, record, environment: environment) else { return nil }
        record.payload.applied = try tables.eligibleFallback(record)
        record.payload.fallback = nil
        try tables.save(record)
        if try updateSyncStoredGroups(tables, removing: before, adding: try tables.groupNames(record), of: record.itemID) {
            groupsChanged = true
        }
        return version.digest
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

    /// Whether a conflict side this Mac accepted on `record`, still eligible, dominates this held arrival: it is
    /// covered, as one the applied version dominates is, so either arrival order ends the same (Astra R1-5).
    func isCoveredByConflictSide(_ record: SyncItemRecord?) throws -> Bool {
        for stored in record?.payload.conflicts ?? [] {
            let side = try stored.version()
            guard side.vector.compare(version.vector) == .dominates else { continue }
            if case .eligible = environment.eligibility.verdict(for: side, wrapEpoch: stored.wrapEpoch) { return true }
        }
        return false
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

    /// After the route: an eligible version accepted here closes the holds it covers; a newer-format hold this
    /// reader now understands goes once its version is processed (#455 Fable R2-2), and a record set aside under
    /// this name is not any more once a version under it opens and verifies.
    mutating func settleHolds(after outcome: SyncApplyOutcome) throws {
        // The permission or recycle change made over a withdrawn version moves onto the version that covered it.
        if outcome == .applied, var intent = try tables.pendingIntent(version.itemID)?.value,
           try isWithdrawnPermissionChange(intent), let base = try intent.base?.vector(),
           version.vector.compare(base) == .dominates {
            intent.base = SyncVersionReference(version)
            try tables.saveIntent(intent)
        }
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
        // Only the record just fetched under the name replaces a set-aside one; a local re-offer never does (F R1-3).
        if outcome != .setAside, !environment.isLocalReoffer {
            try tables.deleteSetAside(SyncRecordName.item(version.itemID).text)
        }
    }
}
