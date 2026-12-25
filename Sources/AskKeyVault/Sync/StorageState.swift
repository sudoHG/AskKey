import Foundation
import GRDB

/// The `sync_state` rows (credential-sync spec → Local storage).
package enum SyncStateKey: String, CaseIterable, Sendable {
    /// Library ID, bound user record name, own admission and head ID, state,
    /// chosen branch digest and freeze reason.
    case binding
    /// The Mac that this one is adding, or the one that adds it (`Enrollment.swift`).
    case enrollment
    /// The Macs that the chains here admitted (`MemberList.swift`).
    case members
    /// The transport's engine state.
    case transport
    /// The database copy of the writer counter, and the highest entry of this Mac seen in the library.
    case counter
    /// The staged records whose apply keeps failing.
    case failing
    /// When a complete fetch was last applied.
    case lastSync = "last-sync"
    case pendingPlan = "pending-plan"
    /// The bytes of the current recovery envelope.
    case recoveryEnvelope = "recovery-envelope"
    /// The digests of replaced recovery envelopes whose records are gone from CloudKit.
    case goneRecoveryEnvelopes = "gone-recovery-envelopes"
    /// The statement and recovery envelope records that are missing or damaged in CloudKit, and when each was last repaired.
    case repairs
    /// The epoch of each item record in CloudKit that no row of `sync_records` stands for.
    case unrecorded
    /// The digests of the statements with which this Mac has set a recovery key that nobody has confirmed, and nothing else.
    case pendingRecoveryKey = "pending-recovery-key"
    /// The Removes that the person confirmed (`RemovalOrders.swift`).
    case removals
}

extension SyncTables {
    package func state(_ key: SyncStateKey) throws -> Data? {
        try row(.state, where: ["key": key.rawValue])?.payload
    }

    package func setState(_ key: SyncStateKey, _ payload: Data) throws {
        try save(.state, [key.rawValue], payload: payload)
    }

    package func deleteState(_ key: SyncStateKey) throws {
        try delete(.state, where: ["key": key.rawValue])
    }

    // MARK: Recycle clock

    /// The local clock of a credential's recycle episode, opened before use.
    package func recycleClock(credentialID: String) throws -> String? {
        guard let row = try row(.recycle, where: ["credential_id": credentialID]) else { return nil }
        guard case .string(let recycledAt) = row.columns[1].storage else {
            throw SyncStorageError.rowRefused(table: SyncTable.recycle.rawValue)
        }
        return recycledAt
    }

    /// A remote recycle or tombstone of a credential not in the bin starts its clock now.
    package func startRecycleClock(credentialID: String, at date: Date) throws {
        try save(.recycle, [credentialID, sharedDateFormatter.string(from: date)], payload: Data())
    }

    /// An apply to a credential already in the bin never moves its clock; without
    /// a clock it first writes one at the row's current `deleted_at`.
    package func keepRecycleClock(credentialID: String, deletedAt: String) throws {
        guard try recycleClock(credentialID: credentialID) == nil else { return }
        try save(.recycle, [credentialID, deletedAt], payload: Data())
    }

    /// Any restore, local or remote, and any purge ends the episode in its transaction.
    package func deleteRecycleClocks(credentialIDs: [String]) throws {
        for id in credentialIDs { try delete(.recycle, where: ["credential_id": id]) }
    }

    // MARK: Identity reset

    /// Identity reset ends the binding, deletes this Mac's envelopes and the
    /// engine state, and keeps credentials, the item mapping and every other sync row. A library
    /// that it was still founding or joining leaves nothing.
    package func deleteIdentityState() throws {
        if let binding = try binding(), binding.state == .joining { return try endJoin(binding, as: .reset) }
        try endBinding(.reset)
        try delete(.envelopes)
        for key in [SyncStateKey.transport, .enrollment] { try deleteState(key) }
    }
}

extension VaultStore {
    /// The recycle clock rows end with the credentials they time; a no-op
    /// before 0004, which never reads a sync table.
    func deleteRecycleClocks(_ db: Database, credentialIDs: [String]) throws {
        try syncTables(in: db)?.deleteRecycleClocks(credentialIDs: credentialIDs)
    }

    /// The recycled credentials due for purge: `deleted_at` is set and the
    /// local recycle clock, or `deleted_at` without one, is on or before the
    /// cutoff. Each clock row that selects a candidate is opened first.
    func recycledCredentialsDue(_ db: Database, cutoff: String) throws -> [CredentialRecord] {
        guard let tables = try syncTables(in: db) else {
            return try CredentialRecord
                .filter(Column("deleted_at") != nil && Column("deleted_at") <= cutoff)
                .order(Column("id"))
                .fetchAll(db)
        }
        let records = try CredentialRecord.fetchAll(db, sql: """
            SELECT "credentials".* FROM "credentials"
            LEFT JOIN "sync_recycle" ON "sync_recycle"."credential_id" = "credentials"."id"
            WHERE "credentials"."deleted_at" IS NOT NULL
              AND coalesce("sync_recycle"."recycled_at", "credentials"."deleted_at") <= ?
            ORDER BY "credentials"."id"
            """, arguments: [cutoff])
        for record in records { _ = try tables.recycleClock(credentialID: record.id) }
        return records
    }
}

extension Vault {
    /// False while the library is not at 0004, for example after 0004 failed:
    /// the library still opens at 0003 and sync shows a storage message
    /// until a later launch completes it.
    package var isSyncStorageAvailable: Bool {
        get throws {
            let store = try store
            return try store.db.read(store.syncTablesExist)
        }
    }

    /// Deletes the sync rows an identity reset ends; a resumed reset repeats it.
    /// Skipped only for a library confirmed to be before 0004.
    func deleteSyncIdentityState() throws {
        let store = try store
        guard store.syncSchema != .beforeSync else { return }
        _ = try store.db.write { try store.syncTables(in: $0)?.deleteIdentityState() }
    }
}
