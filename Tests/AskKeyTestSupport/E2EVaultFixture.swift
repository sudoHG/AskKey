import CryptoKit
import Foundation
import AskKeyBroker
import AskKeyVault

/// Real, process-restartable storage used only by the isolated E2E app build.
/// The key is deliberately fixed test material; it is never a production key.
enum VaultE2EFixture {
    private static let fixedTestKey = SymmetricKey(data: Data(repeating: 0xA5, count: 32))

    static func makeVault() -> Vault {
        let environment = ProcessInfo.processInfo.environment
        guard let debugPath = environment["ASKKEY_DEBUG_RUN_DIRECTORY"],
              let e2ePath = environment["ASKKEY_E2E_RUN_DIRECTORY"],
              !debugPath.isEmpty,
              debugPath == e2ePath else {
            fatalError(
                "AskKey E2E requires ASKKEY_DEBUG_RUN_DIRECTORY and "
                    + "ASKKEY_E2E_RUN_DIRECTORY to name the same isolated directory."
            )
        }

        do {
            guard let directory = try DebugRunDirectory.resolve() else {
                fatalError("AskKey E2E requires a valid isolated Debug run directory.")
            }
            let requested = URL(fileURLWithPath: debugPath, isDirectory: true)
                .standardizedFileURL
            guard directory.standardizedFileURL.path == requested.path else {
                fatalError("AskKey E2E run directory did not pass isolation validation.")
            }

            let databaseURL = directory.appendingPathComponent("e2e-vault.db")
            let isFresh = !FileManager.default.fileExists(atPath: databaseURL.path)
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = databaseURL.path + suffix
                if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                   attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                    fatalError("E2E database files must not be symbolic links")
                }
            }
            let store = try VaultStore(path: databaseURL.path)
            let fileDeliveryManager = try FileDeliveryManager.configured(
                rootURL: directory.appendingPathComponent("deliveries", isDirectory: true)
            )
            let policyStore = E2EPolicyStore(directory: directory)
            if isFresh {
                try policyStore.saveAgentAccessPolicy(AgentAccessPolicyAuthentication.seal(.defaults, using: fixedTestKey))
            }
            let vault = Vault(store: store, key: fixedTestKey, policyStore: policyStore,
                              fileDeliveryManager: fileDeliveryManager)
            if let scenario = environment["ASKKEY_E2E_SCENARIO"], scenario.hasPrefix("approval") {
                try vault.beginManagementSession(using: .allow)
                defer { vault.endManagementSession() }
                let credential: TextCredentialInput = scenario == E2EScreenshotDemo.scenario
                    ? .init(name: E2EScreenshotDemo.credentialName, value: E2EScreenshotDemo.syntheticValue,
                            environmentVariable: E2EScreenshotDemo.environmentVariable, permission: .ask)
                    : .init(name: "E2E Broker Credential", value: "synthetic-e2e-value",
                            environmentVariable: "ASKKEY_E2E_TOKEN", permission: .ask)
                if try !vault.listTextCredentials().contains(where: { $0.name == credential.name }) {
                    _ = try vault.createTextCredential(credential, using: .allow)
                }
            }
            if isFresh, environment["ASKKEY_E2E_SCENARIO"] == E2ESyncScenario.name {
                try vault.beginManagementSession(using: .allow)
                defer { vault.endManagementSession() }
                try E2ESyncScenario.createCredentials(in: vault, isSecondMac: false)
            }
            return vault
        } catch {
            fatalError("AskKey E2E isolated vault could not be opened: \(error)")
        }
    }
}

/// Synthetic process-restart storage inside the validated E2E directory only.
private final class E2EPolicyStore: AppKeyStore {
    private let url: URL
    init(directory: URL) { url = directory.appendingPathComponent("agent-access-policy.fixture") }
    func loadAgentAccessPolicy() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
    func saveAgentAccessPolicy(_ data: Data) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func deleteAgentAccessPolicy() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    func savePendingKey(_ data: Data) throws { throw CocoaError(.featureUnsupported) }
    func loadPendingKey() throws -> Data { throw CocoaError(.featureUnsupported) }
    func promotePendingKey(expected data: Data) throws { throw CocoaError(.featureUnsupported) }
    func loadAppKey() throws -> Data { throw CocoaError(.featureUnsupported) }
    func deleteLegacyKey() throws { }
    func deletePendingKey() throws { }
    func deleteAppKey() throws { }
    // Device items: synthetic files beside the policy fixture, one per account.
    private func deviceURL(_ account: DeviceKeychainAccount) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("\(account.rawValue).fixture")
    }
    func loadDeviceItem(_ account: DeviceKeychainAccount) throws -> Data? {
        let file = deviceURL(account)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
    }
    func saveDeviceItem(_ data: Data, account: DeviceKeychainAccount, onPublication: () -> Void) throws {
        let file = deviceURL(account)
        try data.write(to: file, options: .atomic)
        onPublication()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    func deleteDeviceItem(_ account: DeviceKeychainAccount) throws {
        let file = deviceURL(account)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
}
