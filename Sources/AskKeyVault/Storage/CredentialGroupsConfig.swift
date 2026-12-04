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
/// vault key itself like every credential field. That row is never read: the
/// App deletes it when it opens the library, so empty groups stored by those
/// versions are dropped once. Groups with members live in the authenticated
/// credential rows and are unaffected.
enum CredentialGroupsConfig {
    static let key = "credential_groups_v2"
    static let legacyKey = "credential_groups"
    private static let keyInfo = Data("AskKey credential groups v2\0".utf8)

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

    /// Deletes the legacy row unread. Its vault-key ciphertext cannot be told
    /// apart from another field's, so it never yields group names.
    static func deleteLegacy(_ db: Database) throws {
        try ConfigRecord.deleteOne(db, key: legacyKey)
    }

    private static func derivedKey(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, salt: Data(), info: keyInfo, outputByteCount: 32)
    }
}

extension VaultStore {
    func storedCredentialGroups(key: SymmetricKey) throws -> [String] {
        try db.read { try CredentialGroupsConfig.read($0, vaultKey: key) }
    }

    func deleteLegacyCredentialGroups() throws {
        try db.write { try CredentialGroupsConfig.deleteLegacy($0) }
    }
}
