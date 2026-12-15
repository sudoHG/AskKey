import Foundation
@testable import AskKeyVault

/// The management writes as a view that has just reloaded the row makes them:
/// each passes the row's current tag, so tests about other rules keep their
/// meaning. `CredentialVersionBoundWriteTests` passes loaded tags explicitly.
extension Vault {
    func currentRowTag(_ id: String) -> CredentialRowTag {
        (try? store.credentialRowTag(id: id)) ?? .unloaded
    }

    func updateCredentialPermission(
        id: String, permission: CredentialPermission, using authenticator: ManagementAuthenticator
    ) throws {
        try updateCredentialPermission(id: id, expectedTag: currentRowTag(id), permission: permission,
                                       using: authenticator)
    }

    func updateCredentialMetadata(
        id: String, name: String, usageInstructions: String, groupName: String?,
        permission: CredentialPermission, expiresAt: Date?, using authenticator: ManagementAuthenticator
    ) throws {
        try updateCredentialMetadata(id: id, expectedTag: currentRowTag(id), name: name,
                                     usageInstructions: usageInstructions, groupName: groupName,
                                     permission: permission, expiresAt: expiresAt, using: authenticator)
    }

    func updateCredentialGroup(id: String, groupName: String?, using authenticator: ManagementAuthenticator) throws {
        try updateCredentialGroup(id: id, expectedTag: currentRowTag(id), groupName: groupName, using: authenticator)
    }

    func updateTextCredential(
        id: String, _ input: TextCredentialInput, using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try updateTextCredential(id: id, expectedTag: currentRowTag(id), input, using: authenticator)
    }

    func updateBundleCredential(
        id: String, _ input: BundleCredentialInput, using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try updateBundleCredential(id: id, expectedTag: currentRowTag(id), input, using: authenticator)
    }

    func replaceImportedBundleCredential(
        id: String, components: [CredentialComponentInput], using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try replaceImportedBundleCredential(id: id, expectedTag: currentRowTag(id), components: components,
                                            using: authenticator)
    }

    func updateFileCredential(
        id: String, _ input: FileCredentialInput, using authenticator: ManagementAuthenticator
    ) throws -> ManagedTextCredential {
        try updateFileCredential(id: id, expectedTag: currentRowTag(id), input, using: authenticator)
    }

    func deleteTextCredential(id: String, using authenticator: ManagementAuthenticator) throws {
        try deleteTextCredential(id: id, expectedTag: currentRowTag(id), using: authenticator)
    }

    func restoreRecycledTextCredential(id: String, using authenticator: ManagementAuthenticator) throws {
        try restoreRecycledTextCredential(id: id, expectedTag: currentRowTag(id), using: authenticator)
    }

    func permanentlyDeleteRecycledTextCredential(id: String, using authenticator: ManagementAuthenticator) throws {
        try permanentlyDeleteRecycledTextCredential(id: id, expectedTag: currentRowTag(id), using: authenticator)
    }
}
