import CryptoKit
import Foundation
import AskKeyBroker

extension Vault {
    public func createBundleCredential(
        _ input: BundleCredentialInput,
        using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        return try performCredentialCreation(using: authenticator) {
        let key = try requireKey()
        let prepared = try preparedBundleRecord(
            from: input,
            id: UUID().uuidString,
            key: key,
            existing: nil
        )
        try checkDeliveryMappings(prepared, replacing: nil, key: key)
        try store.insertCredential(prepared)
        return try managedCredential(from: prepared, key: key, includeSecrets: false)
        }
    }

    public func updateBundleCredential(
        id: String,
        _ input: BundleCredentialInput,
        using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        let key = try requireKey()
        let prepared = try performCredentialMutation(id: id) {
            guard let existing = try store.fetchCredential(id: id) else {
                throw VaultError.credentialNotFound(id)
            }
            let prepared = try preparedBundleRecord(from: input, id: id, key: key, existing: existing)
            try checkDeliveryMappings(prepared, replacing: existing, key: key)
            try store.updateCredential(prepared)
            return prepared
        }
        return try managedCredential(from: prepared, key: key, includeSecrets: false)
    }

    /// Replaces imported material without reconstructing redacted management
    /// metadata. The credential keeps its name, group, instructions, notes,
    /// permission and expiry; each existing item keeps its delivery and
    /// masking (`CredentialImportReplacement`).
    public func replaceImportedBundleCredential(
        id: String,
        components: [CredentialComponentInput],
        using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.manageReason)
        let key = try requireKey()
        let imported = try CredentialBundleValidator.validatedComponents(components)
        let prepared = try performCredentialMutation(id: id) {
            guard let stored = try store.fetchCredential(id: id) else {
                throw VaultError.credentialNotFound(id)
            }
            var existing = stored
            // Deliveries come from the authenticated metadata the owner was
            // shown. The outgoing material is never validated against current
            // import limits, so historical credentials stay replaceable.
            let masks = try storedComponentMasks(existing, key: key)
            let current = try CredentialComponentMetadata.read(from: existing, using: key).components.map {
                ManagedCredentialComponent(name: $0.name, kind: $0.payloadKind, value: nil,
                    delivery: $0.delivery, masked: masks[$0.name] ?? true)
            }
            let validated = try CredentialBundleValidator.validatedComponents(
                CredentialImportReplacement.components(imported, replacing: current)
            )
            existing.encryptedPayload = try VaultCrypto.encrypt(JSONEncoder().encode(validated), using: key)
            existing.encryptedComponentMetadata = try CredentialComponentMetadata(components: validated).encrypted(using: key)
            existing.payloadKind = CredentialPayloadKind.bundle.rawValue
            existing.encryptedEnvironmentVariable = nil
            existing.encryptedOriginalFilename = nil
            existing.byteSize = nil
            existing.contentDigest = nil
            existing.updatedAt = sharedDateFormatter.string(from: currentDate)
            try checkDeliveryMappings(existing, replacing: stored, key: key)
            try store.updateCredential(existing)
            return existing
        }
        return try managedCredential(from: prepared, key: key, includeSecrets: false)
    }

    /// Masking by item name. Only bundles store it; single items are masked.
    private func storedComponentMasks(_ record: CredentialRecord, key: SymmetricKey) throws -> [String: Bool] {
        guard record.payloadKind == CredentialPayloadKind.bundle.rawValue else { return [:] }
        let stored = try JSONDecoder().decode([StoredComponentMask].self,
            from: VaultCrypto.decryptData(record.encryptedPayload, using: key))
        return Dictionary(stored.map { ($0.name, $0.masked ?? true) }, uniquingKeysWith: { first, _ in first })
    }
}

/// Reads only names and masking from a stored bundle payload.
private struct StoredComponentMask: Decodable {
    let name: String
    let masked: Bool?
}
