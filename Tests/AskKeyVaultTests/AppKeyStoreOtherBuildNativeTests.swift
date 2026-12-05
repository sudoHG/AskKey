import Foundation
import XCTest
@testable import AskKeyVault

/// Items another build wrote under another bundle name, such as a `Local`
/// build assembled as `AskKeyApp.app` (#368). The App can read them, but
/// `SecItemDelete` refuses to delete them with `errSecInvalidOwnerEdit`.
/// Every save that replaces an item, and every delete, still works (CI only),
/// with interaction not allowed, so none of them needs a prompt.
final class AppKeyStoreOtherBuildNativeTests: XCTestCase {
    private let otherBuildName = "AskKeyApp"

    func testNativeSavesReplaceItemsWrittenUnderAnotherBundleName() throws {
        let fixture = try KeychainNativeTestSupport(test: self)
        let otherBuild = try fixture.copyOfTestRunner(named: otherBuildName)
        XCTAssertNotEqual(otherBuild.lastPathComponent, fixture.application.lastPathComponent)
        let keys = try fixture.makeStore()
        let planted = Data("synthetic-planted".utf8)
        try fixture.withInteractionNotAllowed {
            var items: [String: KeychainNativeTestSupport.NativeItem] = [:]
            for account in DeviceKeychainAccount.allCases {
                items[account.rawValue] = try fixture.addItem(planted, account: account.rawValue, trusting: otherBuild)
            }
            let policyItem = try fixture.addPolicy(planted, trusting: otherBuild)
            // The same code, so the App reads the item; the platform refuses
            // to delete it through SecItemDelete.
            XCTAssertEqual(try keys.loadDeviceItem(.pairedDevices), planted)
            XCTAssertEqual(fixture.secItemDeleteStatus(account: DeviceKeychainAccount.pairedDevices.rawValue),
                           -25244, "errSecInvalidOwnerEdit")

            for account in DeviceKeychainAccount.allCases {
                let value = Data("synthetic-\(account.rawValue)".utf8)
                try keys.saveDeviceItem(value, account: account)
                try fixture.assertOldItemReplaced(XCTUnwrap(items[account.rawValue]), account: account.rawValue)
                try fixture.assertAppOnlyItem(account: account.rawValue)
                XCTAssertEqual(try keys.loadDeviceItem(account), value)
            }
            let policy = Data("synthetic-policy".utf8)
            try keys.saveAgentAccessPolicy(policy)
            try fixture.assertOldItemReplaced(policyItem)
            try fixture.assertAppOnlyPolicy()
            XCTAssertEqual(try keys.loadAgentAccessPolicy(), policy)
        }
    }

    func testNativeResetAndLocalEraseDeleteItemsWrittenUnderAnotherBundleName() throws {
        let fixture = try KeychainNativeTestSupport(test: self)
        let otherBuild = try fixture.copyOfTestRunner(named: otherBuildName)
        let keys = try fixture.makeStore()
        let vault = Vault(paths: .init(directory: fixture.root.appendingPathComponent("library")), keyStore: keys,
                          fileDeliveryManager: try FileDeliveryManager(rootURL: fixture.root.appendingPathComponent("deliveries")))
        let accounts = DeviceKeychainAccount.allCases.map(\.rawValue)
        try fixture.withInteractionNotAllowed {
            try vault.unlock()
            defer { try? vault.store.close() }
            try vault.beginManagementSession(using: .allow)
            for account in accounts { _ = try fixture.addItem(Data("synthetic".utf8), account: account, trusting: otherBuild) }
            XCTAssertNil(try vault.resetDeviceIdentity())
            for account in accounts { XCTAssertNil(try fixture.itemData(account: account), account) }

            // Local erase: the device items, the policy and the vault keys.
            try keys.deleteAgentAccessPolicy()
            try keys.deleteAppKey()
            for account in accounts { _ = try fixture.addItem(Data("synthetic".utf8), account: account, trusting: otherBuild) }
            _ = try fixture.addPolicy(Data("synthetic-policy".utf8), trusting: otherBuild)
            let suffixes = ["", ".pending", ".legacy"]
            for suffix in suffixes {
                try fixture.addVaultKey(Data(repeating: 0x42, count: 32), suffix: suffix, trusting: otherBuild)
            }
            try vault.deleteAllLocalVaultKeys()
            for account in accounts { XCTAssertNil(try fixture.itemData(account: account), account) }
            XCTAssertNil(try fixture.policyData())
            for suffix in suffixes { XCTAssertNil(try fixture.itemData(account: "vault-key", suffix: suffix), suffix) }
        }
    }
}
