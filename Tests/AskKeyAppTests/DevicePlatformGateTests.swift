import AskKeyTestSupport
import AskKeyDevicesTestSupport
import CryptoKit
@testable import AskKeyDevices
@testable import AskKeyVault
import Foundation
import XCTest
@testable import AskKeyAppKit

@MainActor
final class DevicePlatformGateTests: XCTestCase {
    func testOlderSystemsLeaveAStoredPairDormantAcrossEveryDeviceEvent() async throws {
        let library = try AgentAccessPolicyTestLibrary()
        defer { try? library.close() }
        let key = try SymmetricKey(data: library.keys.loadAppKey())
        let phone = SoftwareDeviceIdentity()
        let card = try DeviceCard(bytes: phone.legacyCardBytes(platform: .iOS, at: 1_800_000_000), legacy: true)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 9, count: 16)))
        let list = try PairedDeviceList(devices: [PairedDevice(card: card, pairingID: pair, displayName: "Phone", pairedAt: Date())])
        library.keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(list, using: key)
        for account in Vault.deviceKeyAccounts {
            library.keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(Data([1]), account: account, using: key)
        }
        let original = library.keys.deviceItems

        let previous = AppRuntimeState.configuration
        defer { AppRuntimeState.configuration = previous }
        let backend = FakeDeviceServicesBackend()
        let fetches = expectation(description: "No inbox fetch below macOS 26")
        fetches.isInverted = true
        backend.beforeFetch = { fetches.fulfill() }
        var constructions = 0
        AppRuntimeState.configuration = AppRuntimeConfiguration(makeDeviceServices: {
            constructions += 1
            return backend
        })
        let delegate = AppDelegate()
        for version in 14..<26 {
            delegate.setupDeviceServices(osMajorVersion: version, deviceVault: library.vault)
            DeviceServicesHost.receive(.push(["ck": ["qry": [:]]]))
            DeviceServicesHost.receive(.screenLock)
            DeviceServicesHost.receive(.unlockOrWake)
            DeviceServicesHost.receive(.managementWindowOpened)
            DeviceServicesHost.receive(.pendingRequestsChanged)
            XCTAssertNil(VaultViewModel.devicesSettingsModel)
        }
        await fulfillment(of: [fetches], timeout: 0.05)
        XCTAssertEqual(library.keys.deviceItems, original)
        XCTAssertEqual(constructions, 0)
        XCTAssertEqual(backend.accountChecks, 0)
        XCTAssertTrue(backend.preparedInboxes.isEmpty)
        XCTAssertTrue(backend.transport.namedFetchRequests.isEmpty)
        XCTAssertTrue(backend.transport.sentEnvelopes.isEmpty)
    }
}
