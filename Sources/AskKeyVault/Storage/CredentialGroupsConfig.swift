import CryptoKit
import Foundation
import GRDB

/// The stored group list: group names kept independently of their members,
/// such as empty groups. The list is sealed with AES-GCM under a key derived
/// from the vault key with HKDF-SHA256, an empty salt and the info
/// `AskKey credential groups v2` (with its NUL), with the config key as
/// associated data. No other value uses this key, so ciphertext written for
/// a credential value, note, file or record never opens as group metadata.
///
/// Earlier libraries kept the list under `credential_groups`, sealed with the
/// vault key itself like every credential field. That row is read only by
/// `migrateLegacy`, when the App opens the library.
enum CredentialGroupsConfig {
    static let key = "credential_groups_v2"
    static let legacyKey = "credential_groups"
    private static let keyInfo = Data("AskKey credential groups v2\0".utf8)
    /// AES-GCM combined form: 12-byte nonce, ciphertext, 16-byte tag.
    private static let nonceLength = 12
    private static let minimumSealedLength = nonceLength + 16

    /// A missing, unopenable or undecodable row reads as no stored groups, so
    /// neither an error nor any other plaintext reaches a caller. Groups that
    /// have members are kept in the authenticated credential rows instead.
    static func read(_ db: Database, vaultKey: SymmetricKey) throws -> [String] {
        guard let value = try ConfigRecord.fetchOne(db, key: key)?.value,
              let sealed = Data(base64Encoded: value),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plaintext = try? AES.GCM.open(box, using: derivedKey(vaultKey), authenticating: Data(key.utf8)),
              let names = try? JSONDecoder().decode([String].self, from: plaintext) else { return [] }
        return names
    }

    static func write<Names: Sequence>(_ names: Names, _ db: Database, vaultKey: SymmetricKey) throws
    where Names.Element == String {
        let plaintext = try JSONEncoder().encode(Set(names).sorted())
        guard let sealed = try AES.GCM.seal(plaintext, using: derivedKey(vaultKey),
                                            authenticating: Data(key.utf8)).combined else {
            throw VaultError.encryptionFailed
        }
        try db.execute(sql: "INSERT OR REPLACE INTO config (key, value) VALUES (?, ?)",
                       arguments: [key, sealed.base64EncodedString()])
    }

    /// Moves a legacy row to the current format once. It is adopted only while
    /// no current row exists, and only when its ciphertext is not a copy of
    /// another stored value, it opens with the vault key and it decodes as
    /// unique, valid group names. A rejected row adopts no groups. The legacy
    /// row is then deleted, so it is never read again; a legacy row found next
    /// to a current one is deleted unread.
    static func migrateLegacy(_ db: Database, vaultKey: SymmetricKey) throws {
        guard let legacy = try ConfigRecord.fetchOne(db, key: legacyKey)?.value else { return }
        if try ConfigRecord.fetchOne(db, key: key) == nil {
            try write(legacyNames(legacy, db, vaultKey: vaultKey) ?? [], db, vaultKey: vaultKey)
        }
        try ConfigRecord.deleteOne(db, key: legacyKey)
    }

    private static func legacyNames(_ value: String, _ db: Database, vaultKey: SymmetricKey) throws -> [String]? {
        guard let sealed = Data(base64Encoded: value), sealed.count >= minimumSealedLength,
              try !sharesNonceWithStoredValue(sealed, db),
              let plaintext = try? VaultCrypto.decryptData(sealed, using: vaultKey),
              let names = try? JSONDecoder().decode([String].self, from: plaintext),
              Set(names).count == names.count,
              names.allSatisfy({ (try? CredentialName.displayName(from: $0)) == $0 }) else { return nil }
        return names
    }

    /// AES-GCM nonces are random, so a legacy row whose nonce also starts any
    /// other stored blob or Base64 text was copied from that value's field.
    private static func sharesNonceWithStoredValue(_ sealed: Data, _ db: Database) throws -> Bool {
        let nonce = sealed.prefix(nonceLength)
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            """)
        for table in tables {
            let rows = try Row.fetchCursor(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier)")
            while let row = try rows.next() {
                if table == ConfigRecord.databaseTableName, (row["key"] as String?) == legacyKey { continue }
                for value in row.databaseValues {
                    let bytes: Data?
                    switch value.storage {
                    case .blob(let data): bytes = data
                    case .string(let text): bytes = Data(base64Encoded: text)
                    default: bytes = nil
                    }
                    if let bytes, bytes.count >= minimumSealedLength, bytes.prefix(nonceLength) == nonce {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func derivedKey(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, salt: Data(), info: keyInfo, outputByteCount: 32)
    }
}

extension VaultStore {
    func storedCredentialGroups(key: SymmetricKey) throws -> [String] {
        try db.read { try CredentialGroupsConfig.read($0, vaultKey: key) }
    }

    func migrateLegacyCredentialGroups(key: SymmetricKey) throws {
        try db.write { try CredentialGroupsConfig.migrateLegacy($0, vaultKey: key) }
    }
}
