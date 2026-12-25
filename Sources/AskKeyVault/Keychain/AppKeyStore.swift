import Foundation
import Security

package enum AppKeyStoreError: Error, Equatable, LocalizedError {
    case missingPendingKey
    case missingAppKey
    case securityFailure(OSStatus)
    case conflictingKey
    case conflictingItem(AppKeychainItemKind)
    case policyPersistenceUnknown
    case policyPersistenceUnknownWithConflict(AppKeychainItemKind)
    case policyReadAccessDenied

    package var errorDescription: String? {
        if case .policyReadAccessDenied = self { return AgentAccessPolicyReadFailure.accessDenied.messageKey }
        return conflictingItemKind?.conflictMessage
    }

    var conflictingItemKind: AppKeychainItemKind? {
        switch self {
        case .conflictingItem(let kind), .policyPersistenceUnknownWithConflict(let kind): return kind
        default: return nil
        }
    }

    var policyMayHaveChanged: Bool {
        switch self {
        case .policyPersistenceUnknown, .policyPersistenceUnknownWithConflict: return true
        default: return false
        }
    }
}

final class AppBoundKeyStore: AppKeyStore {
    private static let account = "vault-key"
    private static let policyAccount = "agent-access-policy"
    private static let operationLock = NSRecursiveLock()

    private let legacyService: String
    private let pendingService: String
    private let appService: String
    private let trustedApplicationURL: URL
    private let keychain: PinnedAppKeychain

    init(legacyService: String, pendingService: String, appService: String,
         trustedApplicationURL: URL, keychain: PinnedAppKeychain = .login) {
        self.legacyService = legacyService
        self.pendingService = pendingService
        self.appService = appService
        self.trustedApplicationURL = trustedApplicationURL
        self.keychain = keychain
    }

    func savePendingKey(_ data: Data) throws { try saveAppBound(data, service: pendingService) }
    func loadPendingKey() throws -> Data { try load(service: pendingService, missing: .missingPendingKey) }
    func promotePendingKey(expected data: Data) throws {
        try withKeychain { context in
            // Pending is an ordering marker, never the source of the App key.
            try verify(data, service: pendingService, account: Self.account, context: context)
            guard try findItem(service: appService, account: Self.account, context: context) == nil else {
                throw AppKeyStoreError.conflictingKey
            }
            try add(data, service: appService, account: Self.account, context: context)
            do {
                try verify(data, service: appService, account: Self.account, context: context)
                try verify(data, service: pendingService, account: Self.account, context: context)
            } catch {
                try delete(service: appService, account: Self.account)
                throw error
            }
        }
    }
    func loadAppKey() throws -> Data { try load(service: appService, missing: .missingAppKey) }
    func deleteLegacyKey() throws { try delete(service: legacyService, account: Self.account) }
    func deletePendingKey() throws { try delete(service: pendingService, account: Self.account) }
    func deleteAppKey() throws { try delete(service: appService, account: Self.account) }

    func loadAgentAccessPolicy() throws -> Data? {
        try withKeychain { context in
            guard let item = try findItem(service: appService, account: Self.policyAccount, context: context) else { return nil }
            do { return try context.read(item) }
            catch { throw Self.policyReadError(error, keychainUnlocked: context.isUnlocked) }
        }
    }

    static func policyReadError(_ error: Error, keychainUnlocked: Bool) -> Error {
        guard keychainUnlocked, case let AppKeyStoreError.securityFailure(status) = error,
              [errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired, errSecNoAccessForItem].contains(status) else {
            return error
        }
        return AppKeyStoreError.policyReadAccessDenied
    }

    func saveAgentAccessPolicy(_ data: Data) throws {
        try withKeychain { context in
            // A preflight conflict cannot have changed the persisted value.
            let existing = try findItem(service: appService, account: Self.policyAccount, context: context)
            do {
                if let item = existing {
                    // Never update an existing item's value or access. Only an
                    // item this save just created receives a valid policy.
                    try context.delete(item)
                }
                try add(data, service: appService, account: Self.policyAccount, context: context)
                try verify(data, service: appService, account: Self.policyAccount, context: context)
            } catch {
                // Once replacement starts, an error does not prove which value
                // remains. The caller must keep the in-process pause latched.
                if let kind = (error as? AppKeyStoreError)?.conflictingItemKind {
                    throw AppKeyStoreError.policyPersistenceUnknownWithConflict(kind)
                }
                throw AppKeyStoreError.policyPersistenceUnknown
            }
        }
    }

    func deleteAgentAccessPolicy() throws { try delete(service: appService, account: Self.policyAccount) }

    // Device items live under the App service with the same App-only access
    // as the vault key (ADR 0013); none of these touches the vault-key item.

    func loadDeviceItem(_ account: DeviceKeychainAccount) throws -> Data? {
        try withKeychain { context in
            guard let item = try findItem(service: appService, account: account.rawValue, context: context) else {
                return nil
            }
            let data = try context.read(item)
            guard data.count <= account.maximumItemSize else { throw AppKeyStoreError.conflictingKey }
            return data
        }
    }

    func addDeviceItem(_ data: Data, account: DeviceKeychainAccount) throws {
        guard data.count <= account.maximumItemSize else { throw AppKeyStoreError.conflictingKey }
        try withKeychain { context in
            guard try findItem(service: appService, account: account.rawValue, context: context) == nil else {
                throw AppKeyStoreError.conflictingKey
            }
            try add(data, service: appService, account: account.rawValue, context: context)
            try verify(data, service: appService, account: account.rawValue, context: context)
        }
    }

    func saveDeviceItem(_ data: Data, account: DeviceKeychainAccount, onPublication: () -> Void) throws {
        guard data.count <= account.maximumItemSize else { throw AppKeyStoreError.conflictingKey }
        do {
            try withKeychain { context in
                // Never update an existing item's value or access: only an item
                // this save creates, with App-only access, receives the value.
                if let existing = try findItem(service: appService, account: account.rawValue, context: context) {
                    try context.delete(existing)
                }
                try add(data, service: appService, account: account.rawValue, context: context)
                onPublication()
                try verify(data, service: appService, account: account.rawValue, context: context)
            }
        } catch {
            let summary = AppKeyStoreLog.summary(of: error)
            AppKeyStoreLog.logger.error("Saving the \(account.rawValue, privacy: .public) item failed: \(summary, privacy: .public)")
            throw error
        }
    }

    func deleteDeviceItem(_ account: DeviceKeychainAccount) throws {
        try delete(service: appService, account: account.rawValue)
    }

    private func saveAppBound(_ data: Data, service: String) throws {
        try withKeychain { context in
            if try findItem(service: service, account: Self.account, context: context) != nil {
                // Vault keys are never replaced, even when an existing item has
                // a permissive ACL or its value cannot be read without UI.
                try verify(data, service: service, account: Self.account, context: context)
                return
            }
            try add(data, service: service, account: Self.account, context: context)
            try verify(data, service: service, account: Self.account, context: context)
        }
    }

    private func add(_ data: Data, service: String, account: String, context: PinnedAppKeychain.Context) throws {
        var query = context.query(service: service, account: account)
        query.removeValue(forKey: kSecMatchSearchList as String)
        query[kSecUseKeychain as String] = context.pinned
        query[kSecValueData as String] = data
        query[kSecAttrAccess as String] = try AppKeychainAccess.make(application: trustedApplicationURL)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw AppKeyStoreError.securityFailure(status) }
    }

    private func verify(_ data: Data, service: String, account: String, context: PinnedAppKeychain.Context) throws {
        guard let item = try findItem(service: service, account: account, context: context),
              try context.read(item) == data else { throw AppKeyStoreError.conflictingKey }
    }

    private func load(service: String, missing: AppKeyStoreError) throws -> Data {
        try withKeychain { context in
            guard let item = try findItem(service: service, account: Self.account, context: context) else { throw missing }
            return try context.read(item)
        }
    }

    private func delete(service: String, account: String) throws {
        try withKeychain { context in
            if let item = try findItem(service: service, account: account, context: context) { try context.delete(item) }
        }
    }

    private func findItem(service: String, account: String, context: PinnedAppKeychain.Context) throws -> SecKeychainItem? {
        do { return try context.uniqueItem(service: service, account: account) }
        catch AppKeyStoreError.conflictingKey { throw AppKeyStoreError.conflictingItem(kind(service: service, account: account)) }
    }

    private func kind(service: String, account: String) -> AppKeychainItemKind {
        if account == Self.policyAccount { return .agentAccessPolicy }
        if let device = DeviceKeychainAccount(rawValue: account) { return device.itemKind }
        if service == pendingService { return .pendingKey }
        if service == legacyService { return .legacyKey }
        return .vaultKey
    }

    private func withKeychain<T>(_ operation: (PinnedAppKeychain.Context) throws -> T) throws -> T {
        try keychain.validateAccessAllowed()
        Self.operationLock.lock()
        defer { Self.operationLock.unlock() }
        return try operation(keychain.open())
    }
}

package protocol AppKeyStore: AnyObject {
    func savePendingKey(_ data: Data) throws
    func loadPendingKey() throws -> Data
    func promotePendingKey(expected data: Data) throws
    func loadAppKey() throws -> Data
    func deleteLegacyKey() throws
    func deletePendingKey() throws
    func deleteAppKey() throws
    func loadAgentAccessPolicy() throws -> Data?
    func saveAgentAccessPolicy(_ data: Data) throws
    func deleteAgentAccessPolicy() throws
    /// The device item, or nil when none is stored.
    func loadDeviceItem(_ account: DeviceKeychainAccount) throws -> Data?
    func addDeviceItem(_ data: Data, account: DeviceKeychainAccount) throws
    /// Calls `onPublication` after installing the new App-only item, before any readback or cleanup.
    func saveDeviceItem(_ data: Data, account: DeviceKeychainAccount, onPublication: () -> Void) throws
    func deleteDeviceItem(_ account: DeviceKeychainAccount) throws
}

extension AppKeyStore {
    package func saveDeviceItem(_ data: Data, account: DeviceKeychainAccount) throws {
        try saveDeviceItem(data, account: account, onPublication: {})
    }

    package func addDeviceItem(_ data: Data, account: DeviceKeychainAccount) throws {
        guard try loadDeviceItem(account) == nil else { throw AppKeyStoreError.conflictingKey }
        try saveDeviceItem(data, account: account)
    }
}
