import CryptoKit
import Foundation
import AskKeyBroker

extension Vault {
    /// Refuses a management write whose prepared `record` sets a delivery
    /// mapping to a denied environment name (ADR 0017). A mapping `existing`
    /// already has is carried unchanged and refused at run time instead; an
    /// existing record whose metadata cannot be read carries none. Backup
    /// import does not call this, so a backup restores such a mapping as is.
    func checkDeliveryMappings(_ record: CredentialRecord, replacing existing: CredentialRecord?,
                               key: SymmetricKey) throws {
        let stored = existing.flatMap { try? CredentialComponentMetadata.read(from: $0, using: key) }
        try DeliveryEnvironmentPolicy.checkWrite(
            CredentialComponentMetadata.read(from: record, using: key).components.map(\.delivery),
            keeping: stored?.components.map(\.delivery) ?? []
        )
    }
}

extension ManagedTextCredential {
    /// The first delivery mapping, from the credential's metadata, that agents
    /// cannot use until the owner changes it (ADR 0017).
    public var deniedDeliveryMapping: String? {
        let names = payloadKind == .bundle
            ? components.compactMap(\.delivery.environmentVariable)
            : [environmentVariable].compactMap { $0 }
        return names.first(where: DeliveryEnvironmentPolicy.denies)
    }
}
