import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

@MainActor
final class IdentityResetTests: XCTestCase {
    func testResetCompletesWhileTheOldInboxFetchIsSuspended() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        let entered = expectation(description: "zone fetch is suspended")
        let (release, gate) = AsyncStream<Void>.makeStream()
        world.cloud.callHook = { call in
            guard call.kind == .zoneFetch else { return }
            entered.fulfill()
            await Task.detached { for await _ in release {} }.value
        }
        let services = try XCTUnwrap(world.model.services)
        let oldList = try await services.registry.list()
        XCTAssertEqual(oldList.listAccount, "_user-a")
        let poll = Task { await world.model.processInbox() }
        await fulfillment(of: [entered], timeout: 2)
        world.model.identityBecameUnusable()
        let reset = Task { await world.model.resetIdentity() }
        let finished = expectation(description: "reset completed independently")
        Task { await reset.value; finished.fulfill() }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertTrue(world.keychain.accounts.isEmpty)
        XCTAssertNil(world.model.listAccount)
        XCTAssertEqual(world.model.stage, .welcome)
        gate.finish()
        _ = await poll.value
        await reset.value
        await world.model.runWelcomeChecks()
        XCTAssertThrowsError(try services.listStore.loadPairedDeviceList())
        XCTAssertThrowsError(try services.listStore.savePairedDeviceList(oldList))
        XCTAssertEqual(world.model.stage, .ready)
    }

    func testUnusableServicesCannotFinishOrStartAnAccountRecheck() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        let services = try XCTUnwrap(world.model.services)
        let entered = expectation(description: "account check suspended")
        let (wait, release) = AsyncStream<Void>.makeStream()
        world.cloud.callHook = { call in
            if call.kind == .accountState {
                entered.fulfill()
                for await _ in wait {}
            }
        }
        let recheck = Task { await world.model.refreshAccount() }
        await fulfillment(of: [entered], timeout: 2)
        world.model.identityBecameUnusable()
        world.cloud.clearCalls()
        release.finish()
        await recheck.value
        await world.model.refreshAccount()
        let stale = await world.model.checkAccount(services)
        XCTAssertNil(stale)
        XCTAssertTrue(world.cloud.calls.isEmpty)
        XCTAssertThrowsError(try world.model.deviceAccess.permit())
        XCTAssertNotNil(world.model.resetInbox)
    }

    func testKeysThatNoLongerRestoreShowTheResetAndResetDeletesEverything() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        try await world.pair()
        let phoneID = try world.phone.deviceID

        world.identities.restoringError = .unusable
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .unusableIdentity)

        await relaunched.resetIdentity()
        XCTAssertEqual(relaunched.stage, .welcome)
        XCTAssertEqual(relaunched.welcomeStep, .intro)
        XCTAssertTrue(world.keychain.accounts.isEmpty, "keys and list are deleted")
        XCTAssertNil(world.localState.inboxPosition)
        XCTAssertNil(world.localState.deviceID)
        XCTAssertEqual(world.cloud.removedInboxes, [phoneID], "the inbox is deleted using the stored device ID")
        XCTAssertTrue(relaunched.pairedMacs.isEmpty)
    }

    func testAKeyThatStopsWorkingWhileRunningShowsTheReset() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        try await world.pair()
        let phone = try world.phone
        _ = try await world.mac.sendDeliveryCheck(to: phone.deviceID)
        phone.isUnusable = true
        await world.model.processInbox()
        XCTAssertEqual(world.model.stage, .unusableIdentity)

        await world.model.resetIdentity()
        XCTAssertEqual(world.model.stage, .welcome)
        XCTAssertTrue(world.keychain.accounts.isEmpty)
        XCTAssertEqual(world.cloud.removedInboxes, [phone.deviceID])
        XCTAssertTrue(world.model.deliveryRecords.isEmpty)

        world.identities.restoringError = nil
        await world.model.runWelcomeChecks()
        XCTAssertEqual(world.model.stage, .ready)
        XCTAssertNotEqual(try world.phone.deviceID, phone.deviceID, "pairing again starts from a new identity")
    }

    /// #331: the notification extension's own item, which it writes in the
    /// app's keychain service, goes with the identity.
    func testResetDeletesTheNotificationExtensionsState() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        try await world.pair()
        let pair = try XCTUnwrap(world.model.knownList?.devices.first?.pairingID)
        try world.model.listStore.latchRemoval(pair)
        // Synthetic state, as the extension stores it: no request content.
        try world.keychain.setData(Data(#"{"version":1,"timeSensitive":{},"deliveryChecks":[]}"#.utf8),
                                   for: "notification-service-state")
        world.identities.restoringError = .unusable
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .unusableIdentity)

        await relaunched.resetIdentity()
        XCTAssertEqual(relaunched.stage, .welcome)
        XCTAssertNil(try world.keychain.data(for: "notification-service-state"))
        XCTAssertTrue(world.keychain.accounts.isEmpty)
        XCTAssertEqual(DeviceKeychainAccount.notificationServiceState, "notification-service-state")

        // An extension run that was still going during the reset writes its
        // state again; the next identity still starts without it.
        try world.keychain.setData(Data(#"{"version":1,"timeSensitive":{},"deliveryChecks":[]}"#.utf8),
                                   for: "notification-service-state")
        world.identities.restoringError = nil
        await relaunched.runWelcomeChecks()
        XCTAssertEqual(relaunched.stage, .ready)
        XCTAssertNil(try world.keychain.data(for: "notification-service-state"))
    }

    func testIncompleteStoredKeysAreUnusable() async throws {
        let world = TestWorld()
        try world.keychain.setData(Data([1]), for: "device-message-key")
        await world.model.start()
        XCTAssertEqual(world.model.stage, .unusableIdentity)
        await world.model.resetIdentity()
        XCTAssertEqual(world.model.stage, .welcome)
        XCTAssertTrue(world.keychain.accounts.isEmpty)
    }

    func testReinstalledPhoneWithRefusedListRetainsOldIDThroughInterruptedReset() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        let id = try world.phone.deviceID
        world.localState.removeAll()
        try world.keychain.setData(Data("not a list".utf8), for: "paired-devices")
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .unusableIdentity)
        var writes = 0
        world.keychain.afterMutation = {
            writes += 1
            if writes == 2 { throw CancellationError() }
        }
        await relaunched.resetIdentity()
        XCTAssertTrue(relaunched.resetFailed)
        XCTAssertNil(try world.keychain.data(for: DeviceKeychainAccount.identity))
        XCTAssertEqual(try world.keychain.data(for: DeviceKeychainAccount.deletion), Data([1]) + id.rawValue)
        world.keychain.afterMutation = nil
        let recovered = AppModel(environment: world.environment)
        await recovered.start()
        XCTAssertEqual(world.cloud.removedInboxes, [id])
        XCTAssertEqual(recovered.stage, .welcome)
        XCTAssertTrue(world.keychain.accounts.isEmpty)
    }

    func testAKeychainThatCannotBeReadIsNotTreatedAsUnusable() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        world.keychain.unreadableAccounts = ["paired-devices"]
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .welcome)
        XCTAssertEqual(relaunched.welcomeStep, .failed(.keychainFailed))
        world.keychain.unreadableAccounts = []
        await relaunched.runWelcomeChecks()
        XCTAssertEqual(relaunched.stage, .ready)
        XCTAssertEqual(world.identities.createdCount, 1)
    }

    func testResetOnlyFromTheUnusableScreen() async throws {
        let world = TestWorld()
        await world.setUpPhone()
        await world.model.resetIdentity()
        XCTAssertEqual(world.model.stage, .ready)
        XCTAssertEqual(world.keychain.accounts, [DeviceKeychainAccount.identity, DeviceKeychainAccount.pairedDevices])
    }
}
