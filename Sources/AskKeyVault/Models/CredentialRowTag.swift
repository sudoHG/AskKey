import Foundation

/// The authentication tag of a credential row as a view loaded it. Every
/// management write naming a credential passes it back, and a write against a
/// row that changed since then fails with `VaultError.credentialChanged`
/// instead of overwriting it (credential-sync spec → Permissions).
public struct CredentialRowTag: Hashable, Sendable {
    let bytes: Data

    /// Matches no stored row: a projection that did not come from the Vault.
    public static let unloaded = CredentialRowTag(bytes: Data())

    init(bytes: Data) {
        self.bytes = bytes
    }

    init(_ record: CredentialRecord) {
        self.init(bytes: record.authenticationTag ?? Data())
    }
}
