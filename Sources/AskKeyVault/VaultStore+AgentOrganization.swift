import CryptoKit
import Foundation
import GRDB
import AskKeyBroker

extension VaultStore {
    func agentOrganizationSnapshot(key: SymmetricKey) throws -> AgentOrganizationSnapshot {
        try db.read { db in try agentOrganizationSnapshot(key: key, db: db) }
    }

    private func agentOrganizationSnapshot(key: SymmetricKey, db: Database) throws -> AgentOrganizationSnapshot {
        let records = try CredentialRecord.fetchAll(db).map(authenticatedCredential)
        guard records.allSatisfy({ CredentialPermission(rawValue: $0.permission) != nil }) else {
            throw VaultError.databaseError("Credential has an unknown permission.")
        }
        return .init(records: records, storedGroups: try CredentialGroupsConfig.read(db, vaultKey: key),
                     remoteOnlyGroups: try remoteOnlyGroupNames(db))
    }

    func commitAgentOrganization(_ frozen: FrozenAgentOrganization, requestID: String,
                                 capabilityDigest: String, key: SymmetricKey,
                                 clock: () -> Date, capture: SyncCapture = .unread) throws -> AgentTextWriteResult {
        try db.write { db in
            let snapshot = try agentOrganizationSnapshot(key: key, db: db)
            let names = Set(frozen.groups.map(\.normalizedName))
            guard try snapshot.groupStates(names: names, key: key) == frozen.groups else {
                throw VaultError.credentialChanged
            }
            let records = Dictionary(uniqueKeysWithValues: snapshot.records.map { ($0.id, $0) })
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let committedAt = clock()
            for before in frozen.before {
                guard let current = records[before.id],
                      try encoder.encode(current) == encoder.encode(before) else {
                    throw VaultError.credentialChanged
                }
                if frozen.movedCredentialIDs.contains(before.id) {
                    guard current.deletedAt == nil, current.permission != CredentialPermission.hidden.rawValue else {
                        throw VaultError.credentialUnavailable
                    }
                    if let expiry = current.expiresAt {
                        guard let date = sharedDateFormatter.date(from: expiry), date > committedAt else {
                            throw VaultError.credentialUnavailable
                        }
                    }
                }
            }
            // Merge only named groups into transaction-current state; unrelated
            // App group edits survive this batch.
            var groups = Set(snapshot.storedGroups)
            groups = Set(groups.filter { !names.contains(CredentialName.normalized($0)) })
            groups.formUnion(frozen.finalGroupNames)
            for record in frozen.after {
                guard let current = records[record.id] else { throw VaultError.credentialChanged }
                var record = record
                try applyLocalSyncChange(db, current: current, proposed: &record, refusal: .credentialSyncDecisionPending,
                                         capture: capture)
                try credentialForPersistence(record).update(db)
            }
            if groups != Set(snapshot.storedGroups) { try CredentialGroupsConfig.write(groups, db, vaultKey: key) }
            try captureSyncOrganization(db, frozen)
            try AgentWriteOperationRecord(operationId: frozen.request.operationID, payloadDigest: frozen.digest,
                credentialId: "", operation: BrokerApprovalOperation.organize.rawValue,
                committedAt: sharedDateFormatter.string(from: committedAt), requestId: requestID,
                capabilityDigest: capabilityDigest).insert(db)
            return .init(operationID: frozen.request.operationID, credentialID: "")
        }
    }
}
