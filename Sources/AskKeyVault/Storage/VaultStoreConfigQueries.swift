import Foundation
import CryptoKit
import GRDB

extension VaultStore {
    // MARK: - Config

    func configValue(key: String) throws -> String? {
        try db.read { db in
            try ConfigRecord.filter(Column("key") == key).fetchOne(db)?.value
        }
    }

    func setConfigValue(key: String, value: String?) throws {
        try db.write { db in
            if let value {
                try db.execute(sql: "INSERT OR REPLACE INTO config (key, value) VALUES (?, ?)",
                               arguments: [key, value])
            } else {
                try db.execute(sql: "DELETE FROM config WHERE key = ?", arguments: [key])
            }
        }
    }

    func removeLegacyAgentAccessConfig() throws {
        try db.write { db in
            try db.execute(
                sql: "DELETE FROM config WHERE key IN (?, ?)",
                arguments: [Vault.legacyAgentAccessPolicyConfigKey, Vault.agentAccessPausedConfigKey]
            )
        }
    }

    /// On a member, a created group gets an item created here and a deleted one publishes its
    /// removal, with an intent for every credential it ungroups, in the same transaction.
    func editCredentialGroup(
        _ name: String,
        key: SymmetricKey,
        deleting: Bool,
        updatedAt: String,
        capture: SyncCapture = .unread
    ) throws -> [String] {
        try db.write { db in
            var groups = Set(try CredentialGroupsConfig.read(db, vaultKey: key))
            if deleting { groups.remove(name) } else { groups.insert(name) }
            try CredentialGroupsConfig.write(groups, db, vaultKey: key)
            try deleting ? captureSyncGroupRemoval(db, name: name) : captureSyncGroupCreation(db, name: name)
            var clearedIDs: [String] = []
            if deleting {
                for fetched in try CredentialRecord.fetchAll(db) {
                    let current = try authenticatedCredential(fetched)
                    guard let encrypted = current.encryptedGroupName,
                          try VaultCrypto.decrypt(encrypted, using: key) == name else { continue }
                    var record = current
                    record.encryptedGroupName = nil
                    record.updatedAt = updatedAt
                    try applyLocalSyncChange(db, current: current, proposed: &record, capture: capture)
                    try credentialForPersistence(record).update(db)
                    clearedIDs.append(record.id)
                }
            }
            return clearedIDs
        }
    }
}
