import AskKeyDevicesTestSupport
import CryptoKit
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

@MainActor
final class DeviceUpgradeCoordinatorTests: XCTestCase {
    func testImportedApproverUpgradesWithoutAnyPromptAndActivatesOnAcknowledgement() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        let phone = h.phone
        let pair = PairingID(rawValue: Data(repeating: 12, count: 16))!
        try h.seedLegacyPairing(pair)
        func pollPhone() async throws {
            _ = try await phone.messenger.poll()
            for task in await phone.messenger.upgradeRetryTasks.values { await task.value }
        }
        func pollMac() async throws {
            await h.coordinator.refresh()
            let messenger = try XCTUnwrap(h.coordinator.services?.messenger)
            for task in await messenger.upgradeRetryTasks.values { await task.value }
        }
        await h.coordinator.launch()
        XCTAssertNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
        XCTAssertEqual(h.coordinator.devices.first?.phase, .legacy)
        // Neither a management session nor any authentication takes part.
        h.script.managementActive = false
        h.library.vault.endManagementSession()
        try await pollPhone()
        try await pollMac()
        XCTAssertEqual(h.coordinator.devices.first?.phase, .offered)
        try await pollPhone()
        try await pollMac()
        XCTAssertEqual(h.coordinator.devices.first?.phase, .committing)
        XCTAssertNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
        try await pollPhone()
        try await pollMac()
        XCTAssertEqual(h.coordinator.devices.first?.phase, .active)
        XCTAssertNotNil(h.library.vault.approvalRequests.activeApproverGeneration(pairingID: pair.rawValue))
        XCTAssertTrue(h.script.authenticationReasons.isEmpty)
        XCTAssertTrue(phone.identity.approvalReasons.isEmpty)
        XCTAssertEqual(h.script.loggedEvents.filter {
            if case .upgradePhaseChanged = $0 { return true }
            return false
        }, [.upgradePhaseChanged(from: .legacy, to: .offered), .upgradePhaseChanged(from: .offered, to: .committing),
            .upgradePhaseChanged(from: .committing, to: .active)])
    }

    func testPhaseZeroWithDamagedInboxFinishesAndKeepsUnboundPeersPaused() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        try await h.pairPhone()
        let vault = h.library.vault
        let keys = h.library.keys
        let key = try SymmetricKey(data: keys.loadAppKey())
        let blobs = try XCTUnwrap(vault.storedDeviceIdentityKeyBlobs())
        let owner = try XCTUnwrap(blobs.hybrid?.card)
        var list = try vault.storedPairedDeviceList()
        let peer = try XCTUnwrap(list.devices.first)
        list.listAccount = nil
        keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(list, owner: owner, using: key)
        let pending = try DeviceIdentityItem(blobs: blobs, installed: false, importSource: Data(count: 32))
        keys.deviceItems[.identityV2] = DeviceKeyBlobAuthentication.seal(pending.bytes, account: .identityV2, using: key)
        try Data("{".utf8).write(to: vault.libraryDirectory.appendingPathComponent("device-inbox.json"))

        for _ in 0..<2 {
            await h.relaunch()
            XCTAssertEqual(h.coordinator.availability, .ready)
            XCTAssertEqual(h.coordinator.account, .accountChanged)
            XCTAssertEqual(try vault.storedPairedDeviceList(), list)
            XCTAssertNil(vault.approvalRequests.activeApproverGeneration(pairingID: peer.pairingID.rawValue))
            XCTAssertEqual(try vault.identityItem(keys: keys, key: key)?.installed, true)
        }
        let removed = await h.coordinator.removeDevice(peer.deviceID)
        XCTAssertTrue(removed)
        await h.coordinator.refreshAccount()
        XCTAssertEqual(h.coordinator.account, .available)
        XCTAssertEqual(try vault.storedPairedDeviceList().listAccount, "_synthetic-account-1")
    }

    func testStoredIdentityWithoutEnclaveOffersResetAndInterruptedResetCleansItsInbox() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        let vault = h.library.vault
        let blobs = try SoftwareDeviceIdentity().storedBlobs(platform: .macOS)
        try vault.saveDeviceIdentityKeyBlobs(blobs)
        h.backend.restoreError = .authenticationUnavailable
        await h.coordinator.launch()
        XCTAssertEqual(h.coordinator.availability, .storageUnavailable)
        h.backend.restoreError = nil
        h.backend.isSecureEnclaveAvailable = false
        await h.coordinator.launch()
        XCTAssertEqual(h.coordinator.availability, .identityUnusable)
        let id = try XCTUnwrap(vault.resetDeviceIdentity())
        XCTAssertNil(h.library.keys.deviceItems[.identityV2])
        await h.relaunch()
        XCTAssertEqual(h.backend.removedInboxes, [id])
        XCTAssertEqual(h.coordinator.availability, .ready)
        XCTAssertTrue(h.library.keys.deviceItems.isEmpty)
        await h.relaunch()
        XCTAssertEqual(h.backend.removedInboxes, [id])
    }

    func testOpeningDevicesRecoversAfterKeychainFailsDuringAccountRefresh() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        try await h.pairPhone()
        let old = try XCTUnwrap(h.coordinator.services)
        let active = try XCTUnwrap(h.coordinator.devices.first).pairingID.rawValue
        let approvals = h.vault.approvalRequests
        let generation = try XCTUnwrap(approvals.activeApproverGeneration(pairingID: active))
        let other = try SimulatedPairingPhone(transport: h.transport, clock: h.clock)
        try await h.pair(other, name: "Other phone")
        let revoked = try XCTUnwrap(h.coordinator.devices.first { $0.id == other.deviceID }).pairingID.rawValue
        XCTAssertNotNil(approvals.activeApproverGeneration(pairingID: revoked))
        let locked = AppKeyStoreError.securityFailure(-25308) // errSecInteractionNotAllowed
        h.library.keys.deviceSaveFailure = locked
        let removed = await h.coordinator.removeDevice(other.deviceID)
        XCTAssertFalse(removed)
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: revoked))
        h.library.keys.deviceSaveFailure = nil
        h.library.keys.deviceLoadFailure = locked
        await h.coordinator.accountMayHaveChanged()
        XCTAssertEqual(h.coordinator.availability, .storageUnavailable)
        XCTAssertNil(h.coordinator.services)
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: active))
        XCTAssertThrowsError(try old.messenger.upgradeAccess.token())
        h.library.keys.deviceLoadFailure = nil
        await h.coordinator.devicesOpened()
        XCTAssertEqual(h.coordinator.availability, .ready)
        XCTAssertEqual(h.coordinator.account, .available)
        XCTAssertEqual(h.coordinator.services?.deviceID, old.deviceID)
        XCTAssertEqual(Set(h.coordinator.devices.map(\.id)), [h.phone.deviceID, other.deviceID])
        XCTAssertGreaterThan(try XCTUnwrap(approvals.activeApproverGeneration(pairingID: active)), generation)
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: revoked))

        // Storage can also fail after CloudKit answers, during account adoption.
        let state = try h.vault.loadDeviceInboxState()
        h.library.keys.deviceLoadFailure = locked
        await h.coordinator.apply(.accountChanged(userRecordName: "other"), stored: state, check: h.coordinator.accountCheck)
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: active))
        XCTAssertNil(h.coordinator.services)
        h.library.keys.deviceLoadFailure = nil
        await h.coordinator.devicesOpened()
        XCTAssertNotNil(approvals.activeApproverGeneration(pairingID: active))
        XCTAssertNil(approvals.activeApproverGeneration(pairingID: revoked))
    }

    func testSteadyStateRefusalRetiresBrokerAndQueuedSendsBeforeTheReadReturns() async throws {
        for item in [DeviceKeychainAccount.pairedDevices, .identityV2] {
            let h = try DeviceCoordinatorHarness()
            defer { try? h.close() }
            try await h.pairPhone()
            let row = try XCTUnwrap(h.coordinator.devices.first)
            let permit = try h.vault.deviceAccess.permit(for: row.pairingID)
            XCTAssertNotNil(h.vault.approvalRequests.activeApproverGeneration(pairingID: row.pairingID.rawValue))
            XCTAssertNil(h.library.keys.deviceItems[.writeIntent])
            h.library.keys.deviceItems[item] = Data([0])
            await h.coordinator.publish()
            XCTAssertNil(h.vault.approvalRequests.activeApproverGeneration(pairingID: row.pairingID.rawValue))
            XCTAssertFalse(permit.isValid)
            XCTAssertNil(h.coordinator.services)
            XCTAssertEqual(h.coordinator.availability, item == .pairedDevices ? .listRefused : .identityUnusable)
        }
    }

    func testListReadWithConflictingIntentImmediatelyRetiresCurrentApprovers() async throws {
        let h = try DeviceCoordinatorHarness()
        defer { try? h.close() }
        try await h.pairPhone()
        let services = try XCTUnwrap(h.coordinator.services)
        let id = try XCTUnwrap(h.coordinator.devices.first).pairingID.rawValue
        XCTAssertNotNil(h.vault.approvalRequests.activeApproverGeneration(pairingID: id))
        h.library.keys.deviceItems[.writeIntent] = Data([0])
        do {
            _ = try await services.registry.list()
            XCTFail("unreadable intent should refuse the list")
        } catch { XCTAssertEqual(error as? DeviceStorageError, .identityRefused) }
        XCTAssertNil(h.vault.approvalRequests.activeApproverGeneration(pairingID: id))
        XCTAssertNotEqual(services.storageGeneration, h.vault.deviceAccess.storageGeneration)
        await h.coordinator.publish()
        XCTAssertEqual(h.coordinator.availability, .storageUnavailable)
        XCTAssertNil(h.coordinator.services)
    }

    func testStartupOffersResetForAnOlderListOrARefusedMigrationSource() async throws {
        for phase in ["installed", "importing", "legacy"] {
            let h = try DeviceCoordinatorHarness()
            defer { try? h.close() }
            let keys = h.library.keys
            let key = try SymmetricKey(data: keys.loadAppKey())
            let blobs = try SoftwareDeviceIdentity().storedBlobs(platform: .macOS)
            let old = try PairedDeviceListAuthentication.seal(PairedDeviceList(), using: key)
            switch phase {
            case "installed":
                try h.library.vault.saveDeviceIdentityKeyBlobs(blobs)
                keys.deviceItems[.pairedDevices] = old
            case "importing":
                let item = try DeviceIdentityItem(blobs: blobs, installed: false, importSource: Data(repeating: 7, count: 32))
                keys.deviceItems[.identityV2] = DeviceKeyBlobAuthentication.seal(item.bytes, account: .identityV2, using: key)
                keys.deviceItems[.pairedDevices] = old
            default:
                for (account, data) in zip(Vault.deviceKeyAccounts, [blobs.message, blobs.agreement, blobs.approval]) {
                    keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(data, account: account, using: key)
                }
                keys.deviceItems[.pairedDevices] = Data([0])
            }
            await h.coordinator.launch()
            XCTAssertEqual(h.coordinator.availability, .listRefused, phase)
            XCTAssertNil(h.coordinator.services)
            XCTAssertEqual(h.backend.accountChecks, 0)
            let reset = await h.coordinator.resetIdentity()
            XCTAssertTrue(reset)
            XCTAssertTrue(keys.deviceItems.isEmpty)
            let expectedIDs = phase == "legacy" ? [] : [try XCTUnwrap(blobs.hybrid?.card.deviceID)]
            XCTAssertEqual(h.backend.removedInboxes, expectedIDs, phase)
        }
    }
}
