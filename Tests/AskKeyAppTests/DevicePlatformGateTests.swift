import AskKeyTestSupport
import Foundation
import XCTest
@testable import AskKeyAppKit

@MainActor
final class DevicePlatformGateTests: XCTestCase {
    func testOlderSystemsLeaveAStoredPairDormantAcrossEveryDeviceEvent() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        try await h.pairPhone()
        XCTAssertEqual(h.coordinator.devices.count, 1)
        h.coordinator.stop()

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
            delegate.setupDeviceServices(osMajorVersion: version, deviceVault: h.library.vault)
            DeviceServicesHost.receive(.push(["ck": ["qry": [:]]]))
            DeviceServicesHost.receive(.screenLock)
            DeviceServicesHost.receive(.unlockOrWake)
            DeviceServicesHost.receive(.pendingRequestsChanged)
            XCTAssertNil(VaultViewModel.devicesSettingsModel)
        }
        await fulfillment(of: [fetches], timeout: 0.05)
        XCTAssertEqual(constructions, 0)
        XCTAssertEqual(backend.accountChecks, 0)
        XCTAssertTrue(backend.preparedInboxes.isEmpty)
        XCTAssertTrue(backend.transport.namedFetchRequests.isEmpty)
        XCTAssertTrue(backend.transport.sentEnvelopes.isEmpty)
    }
}
