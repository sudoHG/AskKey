import AskKeyDevices
import Foundation
import GRDB

/// A person's choice for a name collision (credential-sync spec → Conflicts → Name collisions: "the person
/// renames one, keeps both under different names, or keeps one"). Renaming this Mac's own credential is an
/// ordinary edit, which the collision never limits; these choices decide the held arrival.
package enum SyncCollisionChoice: Equatable, Sendable {
    /// The arriving credential is saved under this name.
    case rename(String)
    /// The arriving credential is saved as `<name> <suffix>`, numbered against the name index.
    case keepBoth
    /// This Mac keeps its credential: the arriving item gets this Mac's newest version of it, its waiting send if
    /// any, or, with none, a tombstone.
    case discard
}

/// An arrival held out of the library because another credential here holds its name.
package struct SyncCollision: Equatable, Sendable {
    package let itemID: SyncID
    package let digest: SyncDigest
    /// The name the arrival carries.
    package let name: String
    /// This Mac's credential of the arriving item, if it has one.
    package let credentialID: String?
    /// The Mac that wrote the arrival.
    package let otherWriter: DeviceID
    /// What that Mac is called; nil if this Mac never read it.
    package let macName: String?
    /// The held version of the item that stands here, which comes first; nil when the collision can be decided.
    package let waitsFor: SyncDecisionWait?
    package var isReady: Bool { waitsFor == nil }
}

/// Each choice needs the management session and fresh system authentication and is written with its version's
/// intent in one transaction that marks the held collision decided, so the same digest arriving again is
/// ignored. The intent builds on the pointwise maximum of the held version and this Mac's own, so its version,
/// with a fresh entry, covers the held one everywhere, as a hold's Keep or Discard does.
extension Vault {
    package func syncCollisions() throws -> SyncDecisionList<SyncCollision> {
        try store.readSyncTables { tables in
            let macs = try tables.memberList()
            var collisions = SyncDecisionList<SyncCollision>(missingCount: try tables.unreadableHeldCount(reason: .collision))
            for version in try tables.collisionArrivals().map(\.version) {
                guard case .credential(let credential)? = try? SyncItemContent(version) else { continue }
                try collisions.add(tables) {
                    let record = try tables.itemRecord(version.itemID)
                    return SyncCollision(itemID: version.itemID, digest: version.digest, name: credential.name,
                                         credentialID: record?.credentialID, otherWriter: version.writerDevice,
                                         macName: macs.name(of: version.writerAdmission),
                                         waitsFor: try record.flatMap { try tables.withdrawalWait(on: $0) })
                }
            }
            return collisions
        }
    }

    package func resolveSyncCollision(itemID: SyncID, digest: SyncDigest, choice: SyncCollisionChoice,
                                      renameSuffix: (Int) -> String,
                                      using authenticator: ManagementAuthenticator) throws {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncResolutionCopy.resolveReason)
        let key = try requireKey()
        let store = try store
        guard let held = try store.readSyncTables({ try $0.openCollision(itemID: itemID, digest: digest) }),
              case .credential(var arriving)? = try? SyncItemContent(held.version) else {
            throw SyncResolutionError.notOpen
        }
        // A withdrawn version of the item is decided first, so Discard never takes its content (Fable R1-1).
        guard try !store.readSyncTables({ try $0.isBehindWithdrawal(held.version) }) else {
            throw SyncResolutionError.notReady
        }
        var rows = SyncResolutionRows(allowRemote: syncCapture().allowRemote, now: currentDate)
        switch choice {
        case .rename(let name): arriving.name = try CredentialName.displayName(from: name)
        case .keepBoth: arriving.name = try freeSyncName(for: arriving.name, renameSuffix: renameSuffix, key: key)
        case .discard: break
        }
        if choice != .discard {
            rows.other = try syncAppliedRecord(arriving, key: key)
            rows.otherName = arriving.name
        }
        try withSyncBackgroundChange(gate: .management) { store in
            try store.writeSyncTables { tables in
                guard let current = try tables.openCollision(itemID: itemID, digest: digest), current == held else {
                    throw SyncResolutionError.notOpen
                }
                return ((), try store.resolveSyncCollision(tables, held, arriving: choice == .discard ? nil : arriving,
                                                           rows: rows))
            }
        }
    }
}

extension SyncTables {
    /// The undecided collision held for this version.
    func openCollision(itemID: SyncID, digest: SyncDigest) throws -> SyncInboundItem? {
        guard let held = try heldArrival(itemID: itemID, digest: digest), held.reason == .collision,
              !held.arrival.decided else { return nil }
        let stored = held.arrival.version
        return SyncInboundItem(version: try stored.version(), wrapEpoch: stored.wrapEpoch, systemFields: stored.systemFields)
    }
}

extension VaultStore {
    /// `arriving` is the held credential under its new name, or nil to discard it. Returns the credentials whose
    /// row changed.
    func resolveSyncCollision(_ tables: SyncTables, _ held: SyncInboundItem, arriving: BackupSnapshot.Credential?,
                              rows: SyncResolutionRows) throws -> [String] {
        let itemID = held.version.itemID
        var record = try tables.itemRecord(itemID) ?? SyncItemRecord(itemID: itemID, kind: .credential)
        let base = try tables.coveringBase([held.version], record: record)
        try tables.decideHeld(itemID: itemID, digest: held.version.digest, decision: arriving == nil ? .discard : .keep,
                              covering: base)
        var changed: [String] = []
        let id = try record.credentialID.flatMap { try CredentialRecord.exists(tables.db, key: $0) ? $0 : nil }
        // Rename and Keep Both apply the held version as an arrival would, under another name: what it decides closes
        // first, so only the decisions it leaves open stay on the row (#467 Astra R1-1, Fable R2-1).
        let lifted = arriving == nil ? [] : try tables.closeDecided(&record, by: held.version)
        // So does a held version it dominates, before a new binding takes the item's open holds (#467 Astra R2-3).
        if arriving != nil { changed += try closeCoveredSyncHolds(tables, by: held.version) }
        if let id {
            _ = try updateSyncPermission(tables.db, credentialID: id) { state in
                state.remove(.collision, source: held.version.digest.rawValue)
                lifted.forEach { state.remove(.conflict, source: $0) }
                if let arriving { state.applyVersion(permission: arriving.permission, allowRemote: rows.allowRemote) }
            }
            record.payload.permission = try tables.boundRecord(credentialID: id)?.permission()
            if !changed.contains(id) { changed.append(id) }
        }
        guard let arriving, var row = rows.other else {
            // Discard, with a hold's semantics and implementation (`HeldDiscard.swift`). The row takes back the kept
            // version's recycle state and expiry, with what stays open (Astra R1-2, Fable R1-9).
            let discard = try syncDiscard(tables, of: held.version, on: record)
            if let id, let own = discard.object { try writeLimits(tables, id, of: own, original: record, now: rows.now) }
            try publishDiscard(tables, record: &record, base: base, discard)
            return changed
        }
        // Rename or Keep Both: the held version applies here under its new name, as Keep the Other's would.
        if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db),
           holder.id != id {
            throw VaultError.credentialNameConflict(arriving.name)
        }
        var state = record.payload.permission
            ?? SyncPermissionTable.initial(.arrival(remote: arriving.permission), own: arriving.permission,
                                           allowRemote: rows.allowRemote)
        if id == nil {
            state.applyVersion(permission: arriving.permission, allowRemote: rows.allowRemote)
            // The item's undecided holds and other open collisions, as a binding an apply creates takes them.
            try tables.attachOpenDecisions(of: itemID, to: &state)
            // A row created while frozen takes the freeze (Fable R1-8).
            if try tables.freezesNewRows() { state.add(.freeze) }
        }
        let previous = try id.flatMap { try CredentialRecord.fetchOne(tables.db, key: $0).map(authenticatedCredential) }
        row.id = id ?? UUID().uuidString
        row.permission = state.effective.rawValue
        // Every decision still open on the item keeps its recycle and shorter expiry in the row, as an apply's row
        // does; the version published below stays the arriving one (#467 Astra R2-2).
        let limits = try tables.foldingOpenDecisions(
            of: record, into: SyncRowLimits(deletedAt: row.deletedAt, expiresAt: row.expiresAt), now: rows.now)
        row.deletedAt = limits.deletedAt
        row.expiresAt = limits.expiresAt
        try recycleClock(tables, &row, previous: previous, now: rows.now)
        if previous == nil {
            try credentialForPersistence(row).insert(tables.db)
        } else {
            try credentialForPersistence(row).update(tables.db)
        }
        record.credentialID = row.id
        record.payload.permission = state
        record.payload.deleted = nil
        try record.apply(held)
        try tables.save(record)
        // A version built here that the held one dominates retires as at an apply, so no send carries it again. One
        // concurrent with it, a restriction built after the collision opened, gives way to the covering version, whose
        // base takes in its vector and which carries an outstanding Hide (#467 Astra R1-1).
        try tables.retireBuilt(supersededBy: held.version)
        if let built = try tables.builtVersion(itemID) { try tables.deleteOutbound(sequence: built.sequence) }
        let published = state.publishing(arriving.permission)
        var object = arriving
        object.permission = published
        try tables.saveIntent(SyncIntent(itemID: itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                         credentialID: row.id, base: base, action: .update,
                                         revision: try SyncObjectCoding.encode(object), permission: published,
                                         recycledAt: arriving.deletedAt.map { sharedDateFormatter.string(from: $0) },
                                         decision: SyncIntentDecision(held: held.version.digest.rawValue)))
        if !changed.contains(row.id) { changed.append(row.id) }
        return changed
    }
}
