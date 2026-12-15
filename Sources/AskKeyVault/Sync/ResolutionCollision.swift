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
}

/// Each choice needs the management session and fresh system authentication and is written with its version's
/// intent in one transaction that marks the held collision decided, so the same digest arriving again is
/// ignored. The intent builds on the pointwise maximum of the held version and this Mac's own, so its version,
/// with a fresh entry, covers the held one everywhere, as a hold's Keep or Discard does.
extension Vault {
    package func syncCollisions() throws -> [SyncCollision] {
        try store.readSyncTables { tables in
            try tables.collisionArrivals().compactMap { item in
                guard case .credential(let credential)? = try? SyncItemContent(item.version) else { return nil }
                return SyncCollision(itemID: item.version.itemID, digest: item.version.digest, name: credential.name,
                                     credentialID: try tables.itemRecord(item.version.itemID)?.credentialID,
                                     otherWriter: item.version.writerDevice)
            }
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

    /// Marks a held arrival decided: the same digest arriving again is ignored.
    func decideHeld(itemID: SyncID, digest: SyncDigest) throws {
        guard let found = try heldArrival(itemID: itemID, digest: digest) else { return }
        let (reason, held) = (found.reason, SyncHeldArrival(version: found.arrival.version, decided: true))
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.held, [itemID.rawValue, digest.rawValue, reason.rawValue], payload: try encoder.encode(held))
    }
}

extension VaultStore {
    /// `arriving` is the held credential under its new name, or nil to discard it. Returns the credentials whose
    /// row changed.
    func resolveSyncCollision(_ tables: SyncTables, _ held: SyncInboundItem, arriving: BackupSnapshot.Credential?,
                              rows: SyncResolutionRows) throws -> [String] {
        let itemID = held.version.itemID
        var record = try tables.itemRecord(itemID) ?? SyncItemRecord(itemID: itemID, kind: .credential)
        try tables.decideHeld(itemID: itemID, digest: held.version.digest)
        let pending = try tables.pendingIntent(itemID)?.value
        var covering: SyncVersionVector = held.version.vector
        if let own = try tables.ownVersion(record) { covering = try covering.merged(with: own.vector) }
        if let base = try pending?.base?.vector() { covering = try covering.merged(with: base) }
        let base = SyncVersionReference(digest: held.version.digest, vector: covering)
        var changed: [String] = []
        let id = try record.credentialID.flatMap { try CredentialRecord.exists(tables.db, key: $0) ? $0 : nil }
        if let id {
            _ = try updateSyncPermission(tables.db, credentialID: id) { state in
                state.remove(.collision, source: held.version.digest.rawValue)
                if let arriving { state.applyVersion(permission: arriving.permission, allowRemote: rows.allowRemote) }
            }
            record.payload.permission = try tables.boundRecord(credentialID: id)?.permission()
            changed.append(id)
        }
        guard let arriving, var row = rows.other else {
            // Discard: this Mac's newest version of the item, its waiting send if any, else a tombstone. The row
            // takes back the kept version's recycle state and expiry, with what stays open (Astra R1-2, Fable R1-9).
            if let id, let own = try tables.ownContent(record) {
                try writeLimits(tables, id, of: own, original: record, now: rows.now)
            }
            if var intent = pending {
                intent.base = base
                try tables.saveIntent(intent)
            } else if let id, let own = try tables.ownContent(record) {
                try tables.saveIntent(SyncIntent(itemID: itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                                 credentialID: id, base: base, action: .update,
                                                 revision: try SyncObjectCoding.encode(own), permission: own.permission,
                                                 recycledAt: own.deletedAt.map { sharedDateFormatter.string(from: $0) }))
            } else {
                record.payload.deleted = true
                try tables.save(record)
                try tables.saveIntent(SyncIntent(itemID: itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                                 credentialID: record.credentialID, base: base, action: .delete))
            }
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
            // A row created while frozen takes the freeze, read before it is bound (Fable R1-8).
            if try tables.boundRowsAreFrozen() { state.add(.freeze) }
        }
        let previous = try id.flatMap { try CredentialRecord.fetchOne(tables.db, key: $0).map(authenticatedCredential) }
        row.id = id ?? UUID().uuidString
        row.permission = state.effective.rawValue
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
        let published = state.publishing(arriving.permission)
        var object = arriving
        object.permission = published
        try tables.saveIntent(SyncIntent(itemID: itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                         credentialID: row.id, base: base, action: .update,
                                         revision: try SyncObjectCoding.encode(object), permission: published,
                                         recycledAt: arriving.deletedAt.map { sharedDateFormatter.string(from: $0) }))
        if !changed.contains(row.id) { changed.append(row.id) }
        return changed
    }
}
