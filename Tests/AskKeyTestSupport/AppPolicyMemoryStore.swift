import AskKeyVault
import Foundation

/// A library's keys and device items in memory: the App tests' libraries and the second Mac of the sync flows (#509) each have
/// one of their own.
package final class AppPolicyMemoryStore: AppKeyStore {
    package init() {}

    package var appKey: Data?
    package var pendingKey: Data?
    package var policy: Data?
    package var saveFailure: Error?
    package var loadFailure: Error?
    package var policyReads = 0
    package func savePendingKey(_ data: Data) throws { pendingKey = data }
    package func loadPendingKey() throws -> Data {
        guard let pendingKey else { throw AppKeyStoreError.missingPendingKey }
        return pendingKey
    }
    package func promotePendingKey(expected data: Data) throws {
        guard try loadPendingKey() == data else { throw AppKeyStoreError.conflictingKey }
        appKey = data
    }
    package func loadAppKey() throws -> Data {
        guard let appKey else { throw AppKeyStoreError.missingAppKey }
        return appKey
    }
    package func deleteLegacyKey() throws { }
    package func deletePendingKey() throws { pendingKey = nil }
    package func deleteAppKey() throws { appKey = nil }
    package func loadAgentAccessPolicy() throws -> Data? {
        policyReads += 1
        if let loadFailure { throw loadFailure }
        return policy
    }
    package func saveAgentAccessPolicy(_ data: Data) throws {
        if let saveFailure { throw saveFailure }
        policy = data
    }
    package func deleteAgentAccessPolicy() throws { policy = nil }
    package var deviceItems: [DeviceKeychainAccount: Data] = [:]
    package var deviceSaveFailure: Error?
    package var failingDeviceSaveAccount: DeviceKeychainAccount?
    package var afterDeviceSave: ((DeviceKeychainAccount) throws -> Void)?
    package var deviceLoadFailure: Error?
    package func loadDeviceItem(_ account: DeviceKeychainAccount) throws -> Data? {
        if let deviceLoadFailure { throw deviceLoadFailure }
        return deviceItems[account]
    }
    package func saveDeviceItem(_ data: Data, account: DeviceKeychainAccount, onPublication: () -> Void) throws {
        if let deviceSaveFailure, failingDeviceSaveAccount == nil || failingDeviceSaveAccount == account { throw deviceSaveFailure }
        deviceItems[account] = data
        onPublication()
        try afterDeviceSave?(account)
    }
    package func deleteDeviceItem(_ account: DeviceKeychainAccount) throws { deviceItems[account] = nil }
}
