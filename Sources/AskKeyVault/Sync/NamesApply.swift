import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// Name ownership across a fetch (credential-sync spec → Receiving, step 5): the claims are read
/// in one transaction before any row is inserted, and a rename cycle applies in one transaction
/// through a temporary index value.
extension Vault {
    /// Reads every arrival that would write its credential's content, with who holds its name,
    /// and plans name ownership for the batch. A frozen Mac writes no content and claims nothing.
    func syncNamePlan(_ arrivals: [SyncPreparedArrival?], context: SyncApplyContext) throws -> SyncNamePlan {
        let store = try store
        let environment = SyncApplyEnvironment(eligibility: context.eligibility, allowRemote: false,
                                               frozen: context.frozen, now: currentDate, ownDevice: context.ownDevice)
        let claims = try store.db.read { db in try store.syncNameClaims(db, arrivals, environment: environment) }
        return SyncNamePlan(claims: claims)
    }

    /// Applies a rename cycle under one background exclusive change and in one transaction.
    /// When the rows no longer form the cycle the plan saw, each arrival runs alone instead, so
    /// the name check each apply makes decides it.
    func applySyncRenameCycle(_ arrivals: [SyncPreparedArrival], context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let step = try applySyncStep(context: context) { store, db, environment in
            try store.applySyncRenameCycle(db, arrivals, environment: environment)
                ?? SyncApplyStep(outcomes: [], changed: [], groupsChanged: false)
        }
        if step.outcomes.count == arrivals.count { return step.outcomes }
        return try arrivals.map { arrival in
            try applySyncStep(context: context) { store, db, environment in
                try store.applySyncArrival(db, arrival, environment: environment)
            }.outcomes[0]
        }
    }
}

extension VaultStore {
    /// The claims of a batch, classified in a read with `environment`; the planning read writes
    /// nothing, so the setting it carries does not matter.
    func syncNameClaims(_ db: Database, _ arrivals: [SyncPreparedArrival?],
                        environment: SyncApplyEnvironment) throws -> [SyncNameClaim] {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        return try arrivals.enumerated().compactMap { position, arrival in
            guard let arrival, let row = arrival.record else { return nil }
            let transaction = SyncApplyTransaction(store: self, db: db, tables: tables, environment: environment,
                                                   arrival: arrival)
            guard try transaction.claimsName() else { return nil }
            let itemID = arrival.item.version.itemID
            let own = try tables.itemRecord(itemID)?.credentialID
            let holder: SyncNameClaim.Holder
            if let id = try String.fetchOne(db, sql: #"SELECT "id" FROM "credentials" WHERE "name_index" = ?"#,
                                            arguments: [row.nameIndex]) {
                if id == own {
                    holder = .own
                } else if let bound = try tables.itemRecord(credentialID: id), bound.kind == .credential {
                    holder = .item(bound.itemID)
                } else {
                    holder = .unbound
                }
            } else {
                holder = .none
            }
            return SyncNameClaim(position: position, itemID: itemID, nameIndex: row.nameIndex, holder: holder,
                                 vector: arrival.item.version.vector)
        }
    }

    /// A rename cycle in the caller's transaction, or nil when the rows no longer form it:
    /// every arrival must still claim its name, and each name must be held by the credential
    /// of another arrival in the cycle. Each credential first takes a temporary index value, a
    /// length no real index has, so every name is free; then each arrival applies, and every
    /// credential must have taken its new name.
    func applySyncRenameCycle(_ db: Database, _ arrivals: [SyncPreparedArrival],
                              environment: SyncApplyEnvironment) throws -> SyncApplyStep? {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        var transactions = arrivals.map {
            SyncApplyTransaction(store: self, db: db, tables: tables, environment: environment, arrival: $0)
        }
        var ids: [String] = []
        for transaction in transactions {
            guard try transaction.claimsName(),
                  let id = try tables.itemRecord(transaction.version.itemID)?.credentialID,
                  try CredentialRecord.exists(db, key: id) else { return nil }
            ids.append(id)
        }
        for (transaction, id) in zip(transactions, ids) {
            guard let index = transaction.arrival.record?.nameIndex,
                  let holder = try String.fetchOne(db, sql: #"SELECT "id" FROM "credentials" WHERE "name_index" = ?"#,
                                                   arguments: [index]),
                  holder != id, ids.contains(holder) else { return nil }
        }
        // From the first temporary index on, nothing falls back: the transaction must not commit a temporary value
        // (#457 Astra R1-10 = Fable R1-10).
        for id in ids {
            guard var row = try CredentialRecord.fetchOne(db, key: id).map(authenticatedCredential) else {
                throw VaultError.databaseError("A synced rename cycle did not apply.")
            }
            row.nameIndex = Self.temporaryNameIndex(id)
            try credentialForPersistence(row).update(db)
        }
        var outcomes: [SyncApplyOutcome] = []
        var changed = Set<String>()
        for index in transactions.indices {
            outcomes.append(try transactions[index].run())
            changed.formUnion(try transactions[index].finish())
        }
        for id in ids {
            guard try CredentialRecord.fetchOne(db, key: id)?.nameIndex != Self.temporaryNameIndex(id) else {
                throw VaultError.databaseError("A synced rename cycle did not apply.")
            }
        }
        return SyncApplyStep(outcomes: outcomes, changed: changed, groupsChanged: false)
    }

    /// 33 bytes, so it never equals a 32-byte name index.
    private static func temporaryNameIndex(_ credentialID: String) -> Data {
        Data([0]) + Data(SHA256.hash(data: Data(credentialID.utf8)))
    }
}

extension SyncApplyTransaction {
    /// Whether the arrival would write its credential's content, so it claims its name.
    func claimsName() throws -> Bool {
        guard !environment.frozen, arrival.record != nil, case .credential = arrival.content,
              case .dominate = try route() else { return false }
        return true
    }
}
