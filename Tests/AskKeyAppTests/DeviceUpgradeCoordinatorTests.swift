import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

@MainActor
final class DeviceUpgradeCoordinatorTests: XCTestCase {
    func testAuthenticationPromptUsesTheLocalNameAsAnArgumentInBothLanguages() {
        let key = ManagementAuthenticationAction.upgradeDevice.reasonKey
        let name = "Pocket %@"
        XCTAssertTrue(ManagementAuthenticationSubprocess.accepts(reasonKey: key, argumentCount: 1))
        XCTAssertFalse(ManagementAuthenticationSubprocess.accepts(reasonKey: key, argumentCount: 0))
        XCTAssertFalse(ManagementAuthenticationSubprocess.accepts(reasonKey: name, argumentCount: 0))
        for (language, expected) in [("en", "Upgrade pairing with Pocket %@."), ("zh-Hans", "升级与Pocket %@的配对。")] {
            let prompt = ManagementAuthenticationPresentation(reasonKey: key, reasonArguments: [name], language: language)
            XCTAssertEqual(prompt.reason, expected)
        }
    }

    func testImportedApproverRequiresBothConsentsAndAcknowledgement() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        let mac = SoftwareDeviceIdentity()
        let phone = h.phone
        let key = try SymmetricKey(data: h.library.keys.loadAppKey())
        let blobs = try mac.storedBlobs(platform: .macOS)
        let handles: [(DeviceKeychainAccount, Data)] = [(.messageKey, blobs.message), (.agreementKey, blobs.agreement),
                                                        (.approvalKey, blobs.approval)]
        for (account, handle) in handles {
            h.library.keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(handle, account: account, using: key)
        }
        let pair = PairingID(rawValue: Data(repeating: 12, count: 16))!
        func oldPeer(_ identity: SoftwareDeviceIdentity, _ platform: DevicePlatform, name: String) throws -> PairedDevice {
            let old = try DeviceCard(bytes: identity.legacyCardBytes(platform: platform, at: 1800000000), legacy: true)
            var entry = PairedDevice(card: old, pairingID: pair, displayName: name, pairedAt: h.clock.now())
            entry.isApprover = true
            return entry
        }
        let phones = try PairedDeviceList(devices: [oldPeer(phone.identity, .iOS, name: "Pocket phone")])
        h.library.keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(phones, using: key)
        try h.library.vault.saveDeviceInboxState(DeviceInboxState(listAccount: "_synthetic-account-1"))
        try phone.store.savePairedDeviceList(PairedDeviceList(devices: [oldPeer(mac, .macOS, name: "Studio Mac")]))
        await h.coordinator.launch()
        XCTAssertNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
        _ = try await phone.messenger.poll()
        await h.coordinator.refresh()
        _ = try await phone.messenger.poll()
        try await phone.messenger.consentToUpgrade(peer: mac.deviceID, pairingID: pair, reason: "Upgrade")
        h.clock.advance(by: 31)
        _ = try await phone.messenger.poll()
        await h.coordinator.refresh()
        let row = try XCTUnwrap(h.coordinator.devices.first)
        XCTAssertEqual(row.phase, .authorizing)
        h.script.authenticationResults = [.cancelled]
        await h.coordinator.consentToUpgrade(row)
        XCTAssertEqual(h.coordinator.devices.first?.phase, .authorizing)
        await h.coordinator.consentToUpgrade(row)
        XCTAssertEqual(h.coordinator.devices.first?.phase, .committing)
        XCTAssertNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
        h.clock.advance(by: 31)
        await h.coordinator.refresh()
        _ = try await phone.messenger.poll()
        await h.coordinator.refresh()
        // The previous Ready and its acknowledgement share the per-peer retry budget.
        h.clock.advance(by: 31)
        _ = try await phone.messenger.poll()
        await h.coordinator.refresh()
        XCTAssertEqual(h.coordinator.devices.first?.phase, .active)
        XCTAssertNotNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
    }
}
