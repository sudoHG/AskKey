import CryptoKit
import Foundation

/// The credential and group objects an intent's revision holds and a version carries (credential-sync
/// spec → Items): ADR 0012's snapshot credential object, exactly as backup export writes it, and the
/// group object `{"name", "present"}`, both with sorted keys, no escaped slashes and canonical times.
extension CredentialRecord {
    /// The row's material as whole-credential components, the representation bundles use: legacy
    /// single-material records convert without exposing their values to Broker. Without `validating`,
    /// supported historical material over today's limits is returned as stored, for capture, which
    /// keeps it local; a row that does not open or whose file digest differs still throws.
    func storedComponents(key: SymmetricKey, validating: Bool = true) throws -> [CredentialComponentInput] {
        let components: [CredentialComponentInput]
        switch CredentialPayloadKind(rawValue: payloadKind) {
        case .bundle:
            components = try JSONDecoder().decode([CredentialComponentInput].self,
                from: VaultCrypto.decryptData(encryptedPayload, using: key))
        case .text:
            let variable = try encryptedEnvironmentVariable.map { try VaultCrypto.decrypt($0, using: key) }
            components = [.init(name: Self.legacyComponentName(mapping: variable, fallback: "VALUE"),
                value: .text(try VaultCrypto.decrypt(encryptedPayload, using: key)),
                delivery: variable.map { .environmentVariable($0) } ?? .none)]
        case .file:
            let bytes = try VaultCrypto.decryptData(encryptedPayload, using: key)
            guard let digest = contentDigest, Data(SHA256.hash(data: bytes)) == digest,
                  let filename = encryptedOriginalFilename else {
                throw VaultError.invalidFileCredential(.digestMismatch)
            }
            let variable = try encryptedEnvironmentVariable.map { try VaultCrypto.decrypt($0, using: key) }
            components = [.init(name: Self.legacyComponentName(mapping: variable, fallback: "FILE"),
                value: .file(filename: try VaultCrypto.decrypt(filename, using: key), bytes: bytes),
                delivery: variable.map { .temporaryFile($0) } ?? .none)]
        case nil:
            throw VaultError.databaseError("Credential has an unknown payload kind.")
        }
        return validating ? try CredentialBundleValidator.validatedComponents(components) : components
    }

    private static func legacyComponentName(mapping: String?, fallback: String) -> String {
        // A delivery mapping has its own byte limit; it is not necessarily a valid display name.
        guard let mapping, let name = try? CredentialName.displayName(from: mapping) else { return fallback }
        return name
    }

    /// ADR 0012's snapshot credential object for this row, as backup export writes it; `validating` as
    /// for `storedComponents`.
    func snapshotCredential(key: SymmetricKey, validating: Bool = true) throws -> BackupSnapshot.Credential {
        guard let payloadKind = CredentialPayloadKind(rawValue: payloadKind),
              let permission = CredentialPermission(rawValue: permission) else {
            throw VaultError.databaseError("Credential has an unknown payload kind or permission.")
        }
        return .init(
            name: try VaultCrypto.decrypt(encryptedDisplayName, using: key),
            payloadKind: payloadKind,
            components: try storedComponents(key: key, validating: validating),
            usageInstructions: try VaultCrypto.decrypt(encryptedUsageInstructions, using: key),
            privateNotes: try VaultCrypto.decrypt(encryptedPrivateNotes, using: key),
            groupName: try encryptedGroupName.map { try VaultCrypto.decrypt($0, using: key) },
            permission: permission,
            expiresAt: try expiresAt.map(Self.timestamp),
            createdAt: try Self.timestamp(createdAt),
            updatedAt: try Self.timestamp(updatedAt),
            deletedAt: try deletedAt.map(Self.timestamp)
        )
    }

    private static func timestamp(_ value: String) throws -> Date {
        guard let date = sharedDateFormatter.date(from: value) else {
            throw VaultError.databaseError("Credential expiry is not a valid timestamp.")
        }
        return date
    }
}

extension BackupSnapshot.Credential {
    /// Whether the person's content is the same: everything but the permission, the recycle state and
    /// the created and updated times, which an intent carries apart or which do not identify content.
    func hasSameContent(as other: BackupSnapshot.Credential) -> Bool {
        name == other.name && payloadKind == other.payloadKind && components == other.components
            && usageInstructions == other.usageInstructions && privateNotes == other.privateNotes
            && groupName == other.groupName && expiresAt == other.expiresAt
    }
}

/// Encodes and decodes the objects a version carries. Decoding validates as a reader does.
enum SyncObjectCoding {
    static func encode(_ credential: BackupSnapshot.Credential) throws -> Data {
        try encoder.encode(CodedCredential(credential))
    }

    /// A credential object validated as a reader validates it, before this Mac signs it.
    static func credential(_ content: Data) throws -> BackupSnapshot.Credential {
        try SyncItemContent.credential(content)
    }

    /// A credential object this Mac encoded or already validated, read back without the reader's
    /// checks, so capture never fails a local write over a value only building refuses.
    static func storedCredential(_ content: Data) throws -> BackupSnapshot.Credential {
        guard let credential = try? JSONDecoder().decode(CodedCredential.self, from: content).credential else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        return credential
    }

    static func encodeGroup(name: String, present: Bool) throws -> Data {
        try encoder.encode(GroupObject(name: name, present: present))
    }

    /// The group object's name and presence.
    static func group(_ content: Data) throws -> (name: String, present: Bool) {
        guard case .group(let name, let present) = try SyncItemContent.group(content) else {
            throw SyncContentError.invalid
        }
        return (name, present)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private struct GroupObject: Encodable {
        let name: String
        let present: Bool
    }
}
