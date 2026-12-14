import CryptoKit
import Foundation
import AskKeyBroker

extension Vault {
    /// Refuses a management write whose prepared `record` sets a delivery
    /// mapping to a denied environment name (ADR 0017). Only an item of
    /// `existing` that keeps its name and its delivery carries such a mapping;
    /// delivery refuses it instead. An existing record whose metadata cannot be
    /// read carries none. Backup import does not call this, so a backup
    /// restores such a mapping as is.
    func checkDeliveryMappings(_ record: CredentialRecord, replacing existing: CredentialRecord?,
                               key: SymmetricKey) throws {
        let stored = existing.flatMap { try? CredentialComponentMetadata.read(from: $0, using: key) }?.components ?? []
        let items = try CredentialComponentMetadata.read(from: record, using: key).components
        if let name = DeliveryEnvironmentPolicy.firstDeniedChange(items.map { ($0.name, $0.delivery) },
                                                                  keeping: stored.map { ($0.name, $0.delivery) }) {
            throw DeliveryEnvironmentPolicy.DeniedMapping(name: name)
        }
    }
}

extension DeliveryEnvironmentPolicy {
    /// The first item mapped to a denied name, unless the stored credential
    /// has the same item, by normalized name, with exactly that delivery. A
    /// denied mapping therefore never moves to another item or changes form.
    static func firstDeniedChange(
        _ items: [(name: String, delivery: CredentialComponentDelivery)],
        keeping stored: [(name: String, delivery: CredentialComponentDelivery)]
    ) -> String? {
        let kept = Dictionary(stored.map { (CredentialName.normalized($0.name), $0.delivery) },
                              uniquingKeysWith: { first, _ in first })
        return items.first { item in
            guard let name = item.delivery.environmentVariable, denies(name) else { return false }
            return kept[CredentialName.normalized(item.name)] != item.delivery
        }?.delivery.environmentVariable
    }
}

extension ManagedTextCredential {
    /// The first delivery mapping, from the credential's metadata, that agents
    /// cannot use until the owner changes it (ADR 0017).
    public var deniedDeliveryMapping: String? {
        // Older single-value projections carry their mapping outside components.
        let names = components.isEmpty && payloadKind != .bundle
            ? [environmentVariable].compactMap { $0 }
            : components.compactMap(\.delivery.environmentVariable)
        return names.first(where: DeliveryEnvironmentPolicy.denies)
    }
}
