import AskKeyDevices
import Foundation
import GRDB

/// Confirming a version this Mac built (credential-sync spec → Sending; Heads: a version is confirmed
/// once CloudKit saved it, sent and confirmed or fetched). The confirmed version becomes the item's
/// applied version unless an applied arrival already superseded it; a restriction-only version moves
/// its intent's base to it. The synced permission becomes the confirmed one, which fulfils a Hide
/// intent once it carries Hidden with no decision open.
extension VaultStore {
    /// Confirms the item's built version with this digest in the caller's transaction; false when the
    /// item has none awaiting confirmation with it.
    func confirmSyncBuilt(_ db: Database, _ tables: SyncTables, itemID: SyncID, digest: SyncDigest,
                          wrapEpoch: UInt32, systemFields: Data?) throws -> Bool {
        try confirmSyncBuiltClosingHolds(db, tables, itemID: itemID, digest: digest, wrapEpoch: wrapEpoch,
                                         systemFields: systemFields).confirmed
    }

    /// `confirmSyncBuilt`, also closing the holds the confirmed version covers (`HeldCovered.swift`); returns
    /// the credentials whose row that changed.
    func confirmSyncBuiltClosingHolds(_ db: Database, _ tables: SyncTables, itemID: SyncID, digest: SyncDigest,
                                      wrapEpoch: UInt32, systemFields: Data?) throws -> (confirmed: Bool, changed: [String]) {
        guard let built = try tables.builtVersion(itemID), try built.value.version().digest == digest else {
            return (false, [])
        }
        let version = try built.value.version()
        try tables.deleteOutbound(sequence: built.sequence)
        try tables.recordConfirmedExposureValues(of: version)
        let changed = try closeCoveredSyncHolds(tables, by: version)
        guard var record = try tables.itemRecord(itemID) else { return (true, changed) }
        let item = SyncInboundItem(version: version, wrapEpoch: wrapEpoch, systemFields: systemFields)
        // The record as saved is what the next save is made against, whatever this version decides here.
        if let server = SyncServerRecord(item), record.payload.server != server {
            record.payload.server = server
            try tables.save(record)
        }
        if built.value.restrictionOnly, try standInForLocalOnlyConflict(db, tables, &record, item) {
            return (true, changed)
        }
        if let applied = try record.payload.applied?.version(), version.vector.compare(applied.vector) != .dominates {
            return (true, changed)
        }
        // A branch that a cleanup closed is taken in by what a version was built on, not by the new entry it names.
        try record.apply(item, seen: try built.value.baseVector())
        // A released branch's republished version, once its plan is built, is the one confirmed here.
        if record.payload.republishing == true, try tables.heldPlan(branchID: itemID) == nil {
            record.payload.republishing = nil
        }
        // It took in every version whose restriction applied alone, so none of them still waits.
        let endsRestriction: Bool = try record.payload.restrictedBy.map {
            version.vector.compare(try $0.vector()) == .dominates
        } ?? false
        if endsRestriction { record.payload.restrictedBy = nil }
        try tables.save(record)
        if built.value.restrictionOnly, var intent = try tables.pendingIntent(itemID)?.value {
            // A pending resolution keeps the pointwise maximum it was chosen on (Astra R1-6).
            if intent.resolves != nil, let base = try intent.base?.vector() {
                intent.base = SyncVersionReference(digest: version.digest, vector: try base.merged(with: version.vector))
            } else if try tables.isCoveringIntent(intent), let reference = intent.base {
                // A decision's covering base keeps its vector and the held version it names (Astra R2-3).
                let digest = SyncDigest(rawValue: reference.digest) ?? version.digest
                intent.base = SyncVersionReference(digest: digest, vector: try reference.vector().merged(with: version.vector))
            } else {
                intent.base = SyncVersionReference(version)
            }
            try tables.saveIntent(intent)
        }
        if let id = record.credentialID, case .credential(let content)? = try? SyncItemContent(version) {
            // Unless a branch a cleanup closed still awaits a version deciding it (`awaitResolution`), which this one,
            // applied above, did not dominate.
            let awaits = record.payload.awaitedResolution != nil
            _ = try updateSyncPermission(db, credentialID: id) { state in
                state.synced = content.permission
                if endsRestriction { state.endRestriction() }
                if !awaits { state.fulfillHideIntent(confirmedCurrent: content.permission) }
            }
        }
        return (true, changed)
    }
}

extension VaultStore {
    /// A confirmed Hide published over a local-only conflict's other side stands in for that side: it replaces
    /// the conflicting version and its reason's source, and the original's applied version and the intent's base
    /// stay as they were. False when the version is no such Hide.
    private func standInForLocalOnlyConflict(_ db: Database, _ tables: SyncTables, _ record: inout SyncItemRecord,
                                             _ item: SyncInboundItem) throws -> Bool {
        guard let other = try tables.localOnlySide(record), item.version.vector.compare(other.vector) == .dominates,
              var conflicts = record.payload.conflicts,
              let index = try conflicts.firstIndex(where: { try $0.version().digest == other.digest }),
              case .credential(let content)? = try? SyncItemContent(item.version) else { return false }
        conflicts[index] = SyncStoredVersion(item)
        record.payload.conflicts = conflicts
        try tables.save(record)
        if let id = record.credentialID {
            _ = try updateSyncPermission(db, credentialID: id) { state in
                state.remove(.conflict, source: other.digest.rawValue)
                state.add(.conflict(source: item.version.digest.rawValue, cap: content.permission, isLocalOnly: true))
            }
        }
        return true
    }
}

extension SyncTables {
    /// A version that applies here, by an arrival or by a collision's Rename or Keep Both (#467 Astra R2-2), and
    /// dominates this Mac's version awaiting confirmation retires it in the same transaction: its writer built on it,
    /// so CloudKit held it, and it is never sent again, a send waiting on the collision included.
    func retireBuilt(supersededBy version: SyncItemVersion) throws {
        guard let built = try builtVersion(version.itemID),
              version.vector.compare(try built.value.version().vector) == .dominates else { return }
        // CloudKit held it, so a departure that could read it lists its values (#467 Fable R1-3).
        try recordConfirmedExposureValues(of: try built.value.version())
        try deleteOutbound(sequence: built.sequence)
    }
}

extension SyncApplyTransaction {

    /// The fetched copy of this Mac's own version awaiting confirmation: CloudKit holds it.
    mutating func confirm(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        if let id = record.credentialID { try touch(id) }
        _ = try store.confirmSyncBuilt(db, tables, itemID: record.itemID, digest: version.digest,
                                       wrapEpoch: item.wrapEpoch, systemFields: item.systemFields)
        return .confirmed
    }
}

extension Vault {
    /// CloudKit saved this Mac's version of the item, under `wrapEpoch` with these system fields. Returns false when no
    /// version with that digest awaits confirmation. Whatever was set aside under the record's name has been replaced.
    @discardableResult
    package func confirmSyncVersion(itemID: SyncID, digest: SyncDigest, wrapEpoch: UInt32, systemFields: Data?,
                                    permit: SyncPermit) throws -> Bool {
        // A covered hold it closes lifts `withdrawn`, a change of reasons, so it runs under the background change. The
        // permit is checked inside that one: the check holds the gate's lock, which a local change that waits for the
        // exclusive change may hold already.
        try withSyncBackgroundChange { store in
            try permit.checked {
                try store.writeSyncTables { tables in
                    let result = try store.confirmSyncBuiltClosingHolds(tables.db, tables, itemID: itemID, digest: digest,
                                                                        wrapEpoch: wrapEpoch, systemFields: systemFields)
                    if result.confirmed { try tables.deleteSetAside(SyncRecordName.item(itemID).text) }
                    return (result.confirmed, result.changed)
                }
            }
        }
    }

    /// What the next save of the item's record is made against, and what it must dominate. Nil when this Mac keeps
    /// no record of the item, or has neither fetched nor saved one.
    package func syncServerRecord(itemID: SyncID) throws -> SyncServerRecord? {
        try store.readSyncTables { try $0.itemRecord(itemID)?.payload.server }
    }

    /// The pending intents, in queue order: the changes waiting to send.
    package func syncPendingIntents() throws -> [SyncIntent] {
        try store.readSyncTables { try $0.pendingIntents().map(\.value) }
    }

    /// The versions built here awaiting confirmation, in queue order.
    package func syncBuiltVersions() throws -> [SyncBuiltVersion] {
        try store.readSyncTables { try $0.builtVersions().map(\.value) }
    }
}
