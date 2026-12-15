import CryptoKit
import Foundation
import GRDB
import AskKeyBroker

extension VaultStore {
    func fetchAgentWriteOperation(operationID: String) throws -> AgentWriteOperationRecord? {
        try db.read { db in
            try AgentWriteOperationRecord.fetchOne(db, key: operationID)
        }
    }

    func fetchAgentFileWriteReceipt(requestID: String) throws -> AgentWriteOperationRecord? {
        try db.read { db in
            let records = try AgentWriteOperationRecord.filter(Column("request_id") == requestID).fetchAll(db)
            guard records.count <= 1 else { throw BrokerApprovalError.payloadMismatch }
            return records.first
        }
    }

    func commitAgentTextWrite(
        _ frozen: FrozenAgentTextWrite,
        requestID: String,
        capabilityDigest: String,
        clock: () -> Date,
        resultDigest: String? = nil,
        expectedFileDigest: Data? = nil,
        credentialGroupsKey: SymmetricKey? = nil,
        rebuildComponents: ((CredentialRecord) throws -> CredentialRecord)? = nil,
        capture: SyncCapture = .unread
    ) throws -> AgentTextWriteResult {
        try db.write { db in
            let committedAt = clock()
            if let existing = try AgentWriteOperationRecord.fetchOne(db, key: frozen.operationID) {
                guard existing.payloadDigest == frozen.digest,
                      existing.resultDigest == resultDigest else {
                    throw BrokerApprovalError.payloadMismatch
                }
                guard existing.requestId == requestID,
                      existing.capabilityDigest == capabilityDigest else {
                    throw BrokerApprovalError.requestNotFound
                }
                return .init(operationID: existing.operationId, credentialID: existing.credentialId)
            }

            switch frozen.mutation {
            case .create(let record), .modify(let record, _):
                if let conflict = try CredentialRecord.filter(Column("name_index") == record.nameIndex).fetchOne(db),
                   conflict.id != record.id {
                    // This transaction runs only after approval. Never carry a
                    // conflicting credential's name or identity across the boundary.
                    throw VaultError.agentWriteNameUnavailable
                }
            case .delete: break
            }
            if let group = frozen.groupAssignment {
                guard let key = credentialGroupsKey else { throw VaultError.vaultLocked }
                try commitAgentGroup(group, creationApproved: frozen.summary?.createsGroup == true, key: key, db: db)
            }
            let credentialID: String
            let operation: BrokerApprovalOperation
            switch frozen.mutation {
            case var .create(record):
                try captureSyncCreation(db, &record, capture: capture)
                try credentialForPersistence(record).insert(db)
                credentialID = record.id
                operation = .create
            case let .modify(record, expectedUpdatedAt):
                guard let current = try CredentialRecord.fetchOne(db, key: record.id),
                      current.deletedAt == nil,
                      current.updatedAt == expectedUpdatedAt else {
                    throw VaultError.credentialChanged
                }
                _ = try authenticatedCredential(current)
                try requireFrozenAgentWriteState(current, frozen: frozen)
                if let expectedFileDigest, current.contentDigest != expectedFileDigest {
                    throw VaultError.credentialChanged
                }
                try requireAgentWriteCredentialUnexpired(current, at: committedAt)
                guard frozen.componentChanges.isEmpty || rebuildComponents != nil else { throw BrokerApprovalError.invalidRequest }
                var prepared = try rebuildComponents?(current) ?? record
                try applyLocalSyncChange(db, current: current, proposed: &prepared, refusal: .credentialSyncDecisionPending,
                                         capture: capture)
                try credentialForPersistence(prepared).update(db)
                credentialID = record.id
                operation = .modify
            case let .delete(id, expectedUpdatedAt, deletedAt):
                guard let current = try CredentialRecord.fetchOne(db, key: id),
                      current.deletedAt == nil,
                      current.updatedAt == expectedUpdatedAt else {
                    throw VaultError.credentialChanged
                }
                _ = try authenticatedCredential(current)
                try requireFrozenAgentWriteState(current, frozen: frozen)
                try requireAgentWriteCredentialUnexpired(current, at: committedAt)
                var recycled = current
                recycled.deletedAt = deletedAt
                try applyLocalSyncChange(db, current: current, proposed: &recycled, refusal: .credentialSyncDecisionPending,
                                         capture: capture)
                try credentialForPersistence(recycled).update(db)
                credentialID = id
                operation = .delete
            }
            try AgentWriteOperationRecord(
                operationId: frozen.operationID,
                payloadDigest: frozen.digest,
                credentialId: credentialID,
                operation: operation.rawValue,
                committedAt: sharedDateFormatter.string(from: committedAt),
                requestId: requestID,
                capabilityDigest: capabilityDigest,
                resultDigest: resultDigest
            ).insert(db)
            return .init(operationID: frozen.operationID, credentialID: credentialID)
        }
    }

    private func requireFrozenAgentWriteState(_ current: CredentialRecord, frozen: FrozenAgentTextWrite) throws {
        if let digest = frozen.beforeStateDigest, try current.agentWriteStateDigest() != digest {
            throw VaultError.credentialChanged
        }
    }

    /// Merge against transaction-current groups so concurrent writes cannot
    /// overwrite another group's creation or change the approved spelling.
    private func commitAgentGroup(_ name: String, creationApproved: Bool, key: SymmetricKey, db: Database) throws {
        let stored = try CredentialGroupsConfig.read(db, vaultKey: key)
        var groups = Set(stored)
        // Include groups represented only by active or recycled credentials.
        for raw in try CredentialRecord.fetchAll(db) {
            let record = try authenticatedCredential(raw)
            if let encrypted = record.encryptedGroupName {
                groups.insert(try VaultCrypto.decrypt(encrypted, using: key))
            }
        }
        let matching = groups.sorted().first { CredentialName.normalized($0) == CredentialName.normalized(name) }
        if let matching {
            guard matching == name else { throw VaultError.credentialChanged }
        } else if !creationApproved {
            throw VaultError.credentialChanged
        } else {
            try captureSyncGroupCreation(db, name: name)
        }
        if !stored.contains(name) { try CredentialGroupsConfig.write(stored + [name], db, vaultKey: key) }
    }

    private func requireAgentWriteCredentialUnexpired(
        _ record: CredentialRecord,
        at now: Date
    ) throws {
        guard let storedExpiry = record.expiresAt else { return }
        guard let expiry = sharedDateFormatter.date(from: storedExpiry) else {
            throw VaultError.databaseError("Credential expiry is not a valid timestamp.")
        }
        guard expiry > now else { throw VaultError.credentialUnavailable }
    }
}
