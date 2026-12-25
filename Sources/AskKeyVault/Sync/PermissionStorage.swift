import AskKeyDevices
import Foundation
import GRDB

/// The record last fetched under an item's name, whatever Receiving did with its content, or last confirmed saved
/// (credential-sync spec → Transport seam). The next save under the name is made against its system fields, and then
/// replaces it. So only a version that dominates `version`, or the same digest under a newer wrap epoch, may be saved
/// against them: anything else would remove a version this Mac did not take in.
package struct SyncServerRecord: Codable, Equatable, Sendable {
    package let systemFields: Data
    package let version: SyncVersionReference
    package let wrapEpoch: UInt32
    /// The library that the record is in. The row stays until this Mac is a member of another one.
    package let library: Data?
    /// True once a choice at a fork has left the branch of the chain that `wrapEpoch` is of (`Rewrap.swift`). The chain may
    /// have an epoch with the same number, but its key does not open this record.
    package internal(set) var isOfLeftBranch: Bool?

    /// Nil when the item carries no system fields.
    init?(_ item: SyncInboundItem) {
        guard let systemFields = item.systemFields else { return nil }
        self.systemFields = systemFields
        version = SyncVersionReference(item.version)
        wrapEpoch = item.wrapEpoch
        library = item.version.libraryID.rawValue
    }

    /// Whether the record is under this epoch of the chain.
    func isUnder(_ epoch: UInt32) -> Bool { wrapEpoch == epoch && isOfLeftBranch != true }

    /// The record as a repair has saved it.
    init(_ repair: SyncItemRepair, under wrapEpoch: UInt32, systemFields: Data) {
        (self.systemFields, version, self.wrapEpoch, library) = (systemFields, repair.version, wrapEpoch, repair.library)
    }
}

/// The sealed payload of a `sync_records` row (credential-sync spec → Local storage),
/// a binary property list inside the row's versioned seal. Each part the spec lists is an
/// optional field, added by the task that writes it, so a payload stored earlier reads as
/// having none.
package struct SyncRecordPayload: Codable, Equatable, Sendable {
    /// The base permission, restriction reasons and Hide intent of a bound credential.
    package var permission: SyncPermissionState?
    /// The applied version: a credential's or group's current version, or a branch's.
    package var applied: SyncStoredVersion?
    /// The version the applied one replaced, kept when another admission wrote it.
    package var fallback: SyncStoredVersion?
    /// What CloudKit last held under this item's name, as far as this Mac knows. Nil once it is known to be missing.
    package var server: SyncServerRecord? {
        didSet { if let server { repair?.meet(server) } }
    }
    /// This Mac's last repair of that record (`Repair.swift`).
    package var repair: SyncItemRepair?
    /// Concurrent versions of the original record still open as conflicts here.
    package var conflicts: [SyncStoredVersion]?
    /// A branch closed by a resolution naming it or by its cleanup tombstone.
    package var closed: Bool?
    /// A branch whose applied version a departure held (`HeldCovered.swift`): no conflict while it is, but a newer
    /// eligible version of it still applies and ends this.
    package var withdrawn: Bool?
    /// A branch Keep released and queued to publish again (`HeldDecisionStore.swift`): its conflict is not ready
    /// until that version is confirmed here, and the marker goes then or when the branch closes.
    package var republishing: Bool?
    /// The deletion marker (credential-sync spec → Receiving → Tombstones and recycling): the
    /// item's credential is deleted here for good, by a tombstone that applied or by a permanent
    /// deletion or purge on this Mac. It stays when no copy is left, and clears when a credential
    /// version applies again. See `TombstoneMarker.swift`.
    package var deleted: Bool?
    /// A group item created on this Mac: its group appears to agents while it has no member
    /// (credential-sync spec → Receiving → Groups). On a branch, one this Mac built for its own side,
    /// which it never shows as a conflict with itself. Never set by a remote version.
    package var createdHere: Bool?
    /// On an original record: the branch this Mac built for its own side of the conflict open on the
    /// original (credential-sync spec → Conflicts). It stands for this Mac's side until a version that
    /// dominates it or a resolution naming it applies, or this Mac resolves (`Conflict*`, `Resolution*`).
    package var ownBranch: Data?
    /// On a branch record with no applied version: the original it belongs to, kept when the version built here
    /// that named it retires as the branch closes, so the closed record still belongs to its original (R6 Astra
    /// R2-1).
    package var origin: Data?
    /// On an original record: the last version here of a branch a cleanup closed before a version deciding it applied
    /// here, several such branches' vectors merged, or the earlier marker alone when they do not merge (#467 Fable
    /// R1-1, R1-2, `awaitResolution`). No site fulfils the Hide intent while it is
    /// set, so a conflicting side offered again or a local change publishing nothing never ends it before the resolution
    /// decides at its apply. A version that dominates it clears it, and so does the resolution (`awaitedCleanups`); one
    /// of this Mac's own by what it was built on, not by the new entry it names (`SyncItemRecord.awaitsResolution`).
    package var awaitedResolution: SyncVersionReference?
    /// The cleanups that closed those branches, each until its resolution or a successor of it is here.
    package var awaitedCleanups: [SyncAwaitedCleanup]?
    /// On an original record: the versions whose restriction applied alone while a freeze held their content, their
    /// vectors merged. A version built here that dominates it took them all in, so its confirmation ends
    /// `SyncPermissionState.restricted` (#467 Astra R1-1 = Fable R1-3). Nil while `restricted` is set means some of
    /// them are unknown, and only a version that applies here ends it.
    package var restrictedBy: SyncVersionReference?

    package init(permission: SyncPermissionState? = nil) {
        self.permission = permission
    }

    package init(encoded: Data) throws {
        self = try PropertyListDecoder().decode(Self.self, from: encoded)
    }

    package func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
}

/// A cleanup that closed a branch here before its resolution applied (`SyncRecordPayload.awaitedCleanups`). The resolution
/// names the same pair, and every version whose vector covers the cleanup's was built on that resolution.
package struct SyncAwaitedCleanup: Codable, Equatable, Sendable {
    let resolves: [Data]
    let version: SyncVersionReference

    init(_ cleanup: SyncItemVersion) {
        (resolves, version) = (cleanup.resolves.map(\.rawValue), SyncVersionReference(cleanup))
    }

    func follows(_ version: SyncItemVersion, seen: SyncVersionVector?) -> Bool {
        if !resolves.isEmpty, version.resolves.map(\.rawValue) == resolves { return true }
        guard let seen, let cleanup = try? self.version.vector() else { return false }
        return seen.covers(cleanup)
    }
}

/// A `sync_records` row that binds a credential to an item.
package struct SyncBoundRecord: Equatable, Sendable {
    package let itemID: SyncID
    package let kind: Int64
    package let credentialID: String
    package var payload: SyncRecordPayload

    /// The permission state every bound credential has; a row without one is refused.
    package func permission() throws -> SyncPermissionState {
        guard let permission = payload.permission else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        return permission
    }
}

extension SyncTables {
    /// The opened row bound to this credential, or nil when none is.
    package func boundRecord(credentialID: String) throws -> SyncBoundRecord? {
        try row(.records, where: ["credential_id": credentialID]).map(Self.boundRecord)
    }

    /// Every opened row bound to a credential.
    package func boundRecords() throws -> [SyncBoundRecord] {
        try rows(.records).filter { !$0.columns[2].isNull }.map(Self.boundRecord)
    }

    package func save(_ record: SyncBoundRecord) throws {
        try save(.records, [record.itemID.rawValue, record.kind, record.credentialID],
                 payload: try record.payload.encoded())
    }

    private static func boundRecord(_ row: SyncStoredRow) throws -> SyncBoundRecord {
        guard case .blob(let rawID) = row.columns[0].storage, let itemID = SyncID(rawValue: rawID),
              case .int64(let kind) = row.columns[1].storage,
              case .string(let credentialID) = row.columns[2].storage,
              let payload = try? SyncRecordPayload(encoded: row.payload) else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        return SyncBoundRecord(itemID: itemID, kind: kind, credentialID: credentialID, payload: payload)
    }
}

/// A recomputed row permission. `lowered` asks for revalidation.
package struct SyncPermissionChange: Equatable, Sendable {
    package let credentialID: String
    package let before: CredentialPermission
    package let after: CredentialPermission

    package var changed: Bool { before != after }
    package var lowered: Bool { after.strictness > before.strictness }
}

extension VaultStore {
    /// Changes the permission state of the credential bound to an item and, in the
    /// caller's transaction, sets its row's permission to the state's effective one.
    /// Nil when no item is bound to the credential, its row is gone, or the library is
    /// before 0004. A mapping kept after a permanent deletion keeps the change, its
    /// reasons and holds included, for the decisions still open on its item.
    func updateSyncPermission(_ db: Database, credentialID: String,
                              _ change: (inout SyncPermissionState) throws -> Void) throws -> SyncPermissionChange? {
        guard let tables = try syncTables(in: db),
              var record = try tables.boundRecord(credentialID: credentialID) else { return nil }
        var state = try record.permission()
        try change(&state)
        record.payload.permission = state
        try tables.save(record)
        guard try CredentialRecord.exists(db, key: credentialID) else { return nil }
        return try storeEffectivePermission(db, credentialID: credentialID, state: state)
    }

    /// `updateSyncPermission` for every credential bound to an item, in key order. One whose item row or own row does not
    /// open is passed over, so that it never keeps the others from a freeze: it keeps the permission stored in its own
    /// row (`syncUnreadableRecords`), and no reader takes one that fails its authentication.
    func updateAllSyncPermissions(_ db: Database,
                                  _ change: (inout SyncPermissionState) throws -> Void) throws -> [SyncPermissionChange] {
        guard let tables = try syncTables(in: db) else { return [] }
        return try tables.readableRecords(kind: .credential).compactMap(\.credentialID).compactMap { id in
            do {
                return try updateSyncPermission(db, credentialID: id, change)
            } catch SyncStorageError.rowRefused {
                return nil
            } catch is CredentialRecordAuthenticationError {
                return nil
            }
        }
    }

    /// Binds an existing credential to an item on a new binding, with the state the
    /// table gives its row's permission, and recomputes the row. An item bound to another
    /// credential, or a credential bound to another item, is refused; the same binding
    /// again keeps the row's other payload and starts its permission state over.
    func bindSyncPermission(_ db: Database, credentialID: String, itemID: SyncID,
                            binding: SyncPermissionTable.Binding, allowRemote: Bool) throws -> SyncPermissionChange {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        let (row, own) = try storedPermission(db, credentialID: credentialID)
        let existing = try tables.boundRecord(credentialID: credentialID)
        let refused = SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        if let existing, existing.itemID != itemID { throw refused }
        if existing == nil, try tables.row(.records, where: ["item_id": itemID.rawValue]) != nil { throw refused }
        var record = existing ?? SyncBoundRecord(itemID: itemID, kind: Int64(SyncItemKind.credential.rawValue),
                                                 credentialID: credentialID, payload: SyncRecordPayload())
        var state = SyncPermissionTable.initial(binding, own: own, allowRemote: allowRemote)
        if try tables.freezesNewRows() { state.add(.freeze) }
        record.payload.permission = state
        try tables.save(record)
        if binding == .local { try recordSyncLocalBinding(tables, itemID: itemID, row: row, publishing: state.synced) }
        return try storeEffectivePermission(db, credentialID: credentialID, state: state)
    }

    /// The authenticated row, recycled or not, and its permission. An unknown stored
    /// permission is refused, as every reader refuses it.
    func storedPermission(_ db: Database, credentialID: String) throws
        -> (record: CredentialRecord, permission: CredentialPermission) {
        guard let fetched = try CredentialRecord.fetchOne(db, key: credentialID) else {
            throw VaultError.credentialNotFound(credentialID)
        }
        let record = try authenticatedCredential(fetched)
        guard let permission = CredentialPermission(rawValue: record.permission) else {
            throw VaultError.databaseError("Credential has an unknown permission.")
        }
        return (record, permission)
    }

    /// Writes the effective permission into the row when it differs. The updated time
    /// stays: a recompute is not a content change, and the new row tag already ends
    /// every view and frozen agent write that loaded the old row.
    private func storeEffectivePermission(_ db: Database, credentialID: String,
                                          state: SyncPermissionState) throws -> SyncPermissionChange {
        var (record, before) = try storedPermission(db, credentialID: credentialID)
        let after = state.effective
        if after != before {
            record.permission = after.rawValue
            try credentialForPersistence(record).update(db)
        }
        return SyncPermissionChange(credentialID: credentialID, before: before, after: after)
    }
}
