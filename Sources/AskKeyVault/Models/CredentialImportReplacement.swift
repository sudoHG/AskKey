import Foundation
import AskKeyBroker

/// Replacing a credential's contents from an import changes values only.
/// Each item that already exists keeps its delivery and masking, matched by
/// name; items new to the credential take the delivery the import gives them.
/// The management UI lists `changes` before the owner authenticates, and the
/// Vault stores `components` computed again from the stored record.
public enum CredentialImportReplacement {
    public struct Change: Equatable, Sendable {
        public let name: String
        public let delivery: CredentialComponentDelivery
        public let isNew: Bool

        public init(name: String, delivery: CredentialComponentDelivery, isNew: Bool) {
            self.name = name
            self.delivery = delivery
            self.isNew = isNew
        }
    }

    /// The components a replacement stores.
    public static func components(
        _ imported: [CredentialComponentInput],
        replacing existing: [ManagedCredentialComponent]
    ) -> [CredentialComponentInput] {
        let existingByName = index(existing)
        let matches = imported.map { existingByName[key($0.name)] }
        let kept = zip(imported, matches).map { component, match in
            match.map { keptDelivery($0.delivery, for: component.value) }
        }
        // Kept mappings claim their variables first; a new item never takes one.
        var claimed = Set(kept.compactMap { $0?.environmentVariable })
        return imported.indices.map { index in
            let component = imported[index]
            if let match = matches[index], let delivery = kept[index] {
                return .init(name: component.name, value: component.value, delivery: delivery, masked: match.masked)
            }
            var delivery = component.delivery
            if let variable = delivery.environmentVariable, !claimed.insert(variable).inserted {
                delivery = .none
            }
            return .init(name: component.name, value: component.value, delivery: delivery, masked: component.masked)
        }
    }

    /// Items new to the credential and items whose delivery changes, in import order.
    public static func changes(
        _ imported: [CredentialComponentInput],
        replacing credential: ManagedTextCredential
    ) -> [Change] {
        let existing = existingComponents(of: credential)
        let existingByName = index(existing)
        return components(imported, replacing: existing).compactMap { component in
            guard let match = existingByName[key(component.name)] else {
                return Change(name: component.name, delivery: component.delivery, isNew: true)
            }
            guard match.delivery != component.delivery else { return nil }
            return Change(name: component.name, delivery: component.delivery, isNew: false)
        }
    }

    /// A single text or file credential is replaced as its one projected item.
    static func existingComponents(of credential: ManagedTextCredential) -> [ManagedCredentialComponent] {
        guard credential.payloadKind != .bundle else { return credential.components }
        return CredentialComponentMetadata(singleKind: credential.payloadKind, mapping: credential.environmentVariable)
            .components.map { .init(name: $0.name, kind: $0.payloadKind, value: nil, delivery: $0.delivery) }
    }

    /// A file cannot travel in an environment variable, so its path takes that variable.
    private static func keptDelivery(
        _ delivery: CredentialComponentDelivery,
        for value: CredentialComponentValue
    ) -> CredentialComponentDelivery {
        if case .environmentVariable(let variable) = delivery, case .file = value {
            return .temporaryFile(variable)
        }
        return delivery
    }

    private static func index(_ components: [ManagedCredentialComponent]) -> [String: ManagedCredentialComponent] {
        Dictionary(components.map { (key($0.name), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func key(_ name: String) -> String {
        CredentialName.normalized((try? CredentialName.displayName(from: name)) ?? name)
    }
}
