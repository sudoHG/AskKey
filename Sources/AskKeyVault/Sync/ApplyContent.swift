import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation

/// What an item version carries, validated as creation is (credential-sync spec → Items).
/// JSON content is checked for its exact key set and canonical timestamps, never re-encoded
/// and compared. A version whose content fails validation is set aside.
enum SyncItemContent: Equatable {
    /// ADR 0012's snapshot credential object, for a credential or a branch.
    case credential(BackupSnapshot.Credential)
    /// `{"name": <display name>, "present": <bool>}`.
    case group(name: String, present: Bool)
    /// A deletion, a branch made from a deletion, or a cleanup tombstone.
    case tombstone
    /// A content format above 1: only the structural rules were checked, and the version is
    /// held unapplied.
    case newer

    init(_ version: SyncItemVersion) throws {
        if version.meaning == .newerContent {
            self = .newer
        } else if version.contentFormat == SyncItemVersion.tombstoneFormat {
            self = .tombstone
        } else if version.kind == .group {
            self = try Self.group(version.content)
        } else {
            self = .credential(try Self.credential(version.content))
        }
    }

    /// The permission a credential version carries; nil for a tombstone, which carries none.
    var permission: CredentialPermission? {
        if case .credential(let credential) = self { return credential.permission }
        return nil
    }

    /// The credential object with exactly its keys, validated by `BackupSnapshot.Credential
    /// .validate` with its group-list check replaced by a group-name check, plus the mapping
    /// policy: a component mapped to a denied environment name is refused.
    private static func credential(_ content: Data) throws -> BackupSnapshot.Credential {
        guard let credential = try? JSONDecoder().decode(CodedCredential.self, from: content).credential else {
            throw SyncContentError.invalid
        }
        // Every group name equals its display form: empty is invalid, absent means Ungrouped.
        if let group = credential.groupName, (try? CredentialName.displayName(from: group)) != group {
            throw SyncContentError.invalid
        }
        do {
            try credential.validate(groups: Set([credential.groupName].compactMap { $0 }))
        } catch {
            throw SyncContentError.invalid
        }
        guard DeliveryEnvironmentPolicy.firstDenied(credential.components.map(\.delivery)) == nil else {
            throw SyncContentError.invalid
        }
        return credential
    }

    private static func group(_ content: Data) throws -> SyncItemContent {
        guard let group = try? JSONDecoder().decode(CodedGroup.self, from: content),
              (try? CredentialName.displayName(from: group.name)) == group.name else {
            throw SyncContentError.invalid
        }
        return .group(name: group.name, present: group.present)
    }
}

enum SyncContentError: Error, Equatable {
    case invalid
}

/// A group version's object, with exactly its two keys.
private struct CodedGroup: Decodable {
    let name: String
    let present: Bool

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: BackupCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == ["name", "present"] else {
            throw SyncContentError.invalid
        }
        name = try container.decode(String.self, forKey: "name")
        present = try container.decode(Bool.self, forKey: "present")
    }
}

extension Vault {
    /// The credential row a validated credential version applies as, under the placeholder ID
    /// the apply replaces: prepared as creation prepares it, without a name check (the apply
    /// checks the name index in its transaction), with the version's times and recycle state.
    /// The permission is the apply's to set.
    func syncAppliedRecord(_ credential: BackupSnapshot.Credential, key: SymmetricKey) throws -> CredentialRecord {
        var record: CredentialRecord
        switch (credential.payloadKind, credential.components.first?.value) {
        case (.bundle, _):
            record = try preparedBundleRecord(from: .init(
                name: credential.name, components: credential.components, usageInstructions: credential.usageInstructions,
                privateNotes: credential.privateNotes, groupName: credential.groupName, permission: credential.permission,
                expiresAt: credential.expiresAt
            ), id: "", key: key, existing: nil, checkNameAvailability: false)
        case (.text, .text(let value)?) where credential.components.count == 1:
            record = try preparedRecord(from: .init(
                name: credential.name, value: value, usageInstructions: credential.usageInstructions,
                privateNotes: credential.privateNotes, groupName: credential.groupName,
                environmentVariable: credential.components[0].delivery.environmentVariable,
                permission: credential.permission, expiresAt: credential.expiresAt
            ), id: "", key: key, existing: nil, checkNameAvailability: false)
        case (.file, .file(let filename, let bytes)?) where credential.components.count == 1:
            record = try syncAppliedFileRecord(credential, file: try FileImport.FrozenFile(originalFilename: filename,
                                                                                          bytes: bytes), key: key)
        default:
            throw SyncContentError.invalid
        }
        record.createdAt = sharedDateFormatter.string(from: credential.createdAt)
        record.updatedAt = sharedDateFormatter.string(from: credential.updatedAt)
        record.deletedAt = credential.deletedAt.map { sharedDateFormatter.string(from: $0) }
        return record
    }

    /// Mirrors the file creation path's record, which has no shared preparation without a
    /// name check.
    private func syncAppliedFileRecord(_ credential: BackupSnapshot.Credential, file: FileImport.FrozenFile,
                                       key: SymmetricKey) throws -> CredentialRecord {
        let displayName = try CredentialName.displayName(from: credential.name)
        let group = try CredentialName.optionalDisplayName(credential.groupName)
        try CredentialFieldValidation.usageInstructions(credential.usageInstructions)
        let mapping = try optionalEnvironmentVariable(credential.components[0].delivery.environmentVariable)
        return CredentialRecord(
            id: "",
            nameIndex: CredentialIndex.hash(normalizedName: CredentialName.normalized(displayName), vaultKey: key),
            encryptedDisplayName: try VaultCrypto.encrypt(displayName, using: key),
            encryptedPayload: try VaultCrypto.encrypt(file.bytes, using: key),
            encryptedUsageInstructions: try VaultCrypto.encrypt(credential.usageInstructions, using: key),
            encryptedPrivateNotes: try VaultCrypto.encrypt(credential.privateNotes, using: key),
            encryptedGroupName: try group.map { try VaultCrypto.encrypt($0, using: key) },
            encryptedEnvironmentVariable: try mapping.map { try VaultCrypto.encrypt($0, using: key) },
            payloadKind: CredentialPayloadKind.file.rawValue,
            permission: credential.permission.rawValue,
            expiresAt: credential.expiresAt.map { sharedDateFormatter.string(from: $0) },
            createdAt: "",
            updatedAt: "",
            encryptedOriginalFilename: try VaultCrypto.encrypt(file.originalFilename, using: key),
            byteSize: file.byteSize,
            contentDigest: file.contentDigest,
            deletedAt: nil,
            encryptedComponentMetadata: try CredentialComponentMetadata(singleKind: .file, mapping: mapping).encrypted(using: key)
        )
    }
}
