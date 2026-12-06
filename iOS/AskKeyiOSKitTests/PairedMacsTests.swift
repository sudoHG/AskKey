import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

@MainActor
final class PairedMacsTests: XCTestCase {
    private var world: TestWorld!

    override func setUp() async throws {
        world = TestWorld()
        await world.setUpPhone()
        try await world.pair()
    }

    override func tearDown() async throws {
        world = nil
    }

    private var macRowID: String { world.macIdentity.deviceID.text }

    func testReinstallOnOriginalAccountAcceptsRequestFromPairedMac() async throws {
        world.localState.removeAll()
        let reinstalled = AppModel(environment: world.environment)
        await reinstalled.start()
        XCTAssertEqual(reinstalled.stage, .ready)
        XCTAssertEqual(world.localState.inboxPosition, InboxPosition(userRecordName: "_user-a", token: nil))
        let request = try await world.sendRequest()
        await reinstalled.processInbox()
        XCTAssertNil(reinstalled.accountNotice)
        XCTAssertEqual(reinstalled.requests.map(\.id), [request.sealed.messageID.text])
        await reinstalled.decide(.allowOnce, requestID: request.sealed.messageID.text)
        let decisions = try await world.decisions()
        XCTAssertEqual(decisions.map { $0.decision.code }, [.allowOnce])
        XCTAssertEqual(world.identities.createdCount, 1)
    }

    func testReinstallOnAnotherAccountPausesUntilOriginalAccountReturns() async throws {
        world.localState.removeAll()
        world.cloud.accountState = .available(userRecordName: "_user-b")
        let reinstalled = AppModel(environment: world.environment)
        await reinstalled.start()
        let request = try await world.sendRequest()
        await reinstalled.processInbox()
        XCTAssertEqual(reinstalled.accountNotice, .previousAccount)
        XCTAssertTrue(reinstalled.requests.isEmpty)
        XCTAssertEqual(try reinstalled.listStore.loadPairedDeviceList().listAccount, "_user-a")
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await reinstalled.processInbox()
        XCTAssertEqual(reinstalled.requests.map(\.id), [request.sealed.messageID.text])
    }

    private func removeBindingFromStoredList() throws {
        var list = try world.model.listStore.loadPairedDeviceList()
        list.listAccount = nil
        let owner = try XCTUnwrap(world.phone.frozenCard)
        try world.keychain.setData(list.serialized(owner: owner), for: DeviceKeychainAccount.pairedDevices)
    }

    func testInstalledUnboundListIgnoresAMatchingCachedAccount() async throws {
        try removeBindingFromStoredList()
        world.localState.inboxPosition = InboxPosition(userRecordName: "_user-b", token: Data([1]))
        world.cloud.accountState = .available(userRecordName: "_user-b")
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        await relaunched.processInbox()
        XCTAssertEqual(relaunched.accountNotice, .previousAccount)
        XCTAssertNil(try relaunched.listStore.loadPairedDeviceList().listAccount)
        XCTAssertNil(world.localState.inboxPosition)
    }

    func testUnboundOldListRequiresRemovalBeforeAccountAdoption() async throws {
        try removeBindingFromStoredList()
        world.localState.removeAll()
        let reinstalled = AppModel(environment: world.environment)
        await reinstalled.start()
        await reinstalled.processInbox()
        XCTAssertEqual(reinstalled.accountNotice, .previousAccount)
        XCTAssertNil(try reinstalled.listStore.loadPairedDeviceList().listAccount)
        let removed = await reinstalled.removeMac(id: macRowID)
        XCTAssertTrue(removed)
        XCTAssertNil(reinstalled.accountNotice)
        XCTAssertEqual(try reinstalled.listStore.loadPairedDeviceList().listAccount, "_user-a")
    }

    func testRemovalTakesEffectAtOnceAndSendsAnUnpairNotice() async throws {
        let phoneID = try world.phone.deviceID
        await world.model.removeMac(id: macRowID)
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
        XCTAssertEqual(world.model.listNotice, .removed(name: TestWorld.macName, macWasTold: true))
        XCTAssertEqual(world.cloud.sent(.unpairNotice, from: phoneID).count, 1)
        _ = try await world.mac.poll()
        let macList = try await world.mac.pairedDevices()
        XCTAssertTrue(macList.isEmpty, "the Mac removes this iPhone when it processes the notice")
    }

    func testReplacementChangesAuthorizationOnlyWhenTheListWriteSucceeds() throws {
        let store = world.model.listStore
        let original = try store.loadPairedDeviceList()
        let old = try XCTUnwrap(original.devices.first)
        let replacement = PairedDevice(card: old.card, pairingID: try XCTUnwrap(PairingID(rawValue: Data(repeating: 3, count: 16))),
                                       displayName: old.displayName, pairedAt: world.clock.now())
        var next = original
        _ = try next.apply(.add(replacement))
        world.keychain.rejectWrite = { account, _ in account == DeviceKeychainAccount.pairedDevices }
        XCTAssertThrowsError(try store.savePairedDeviceList(next))
        world.keychain.rejectWrite = nil
        let reopened = PairedDeviceListKeychainStore(store: world.keychain)
        XCTAssertEqual(try reopened.loadPairedDeviceList(), original)
        XCTAssertFalse(reopened.access.isRevoked(old.pairingID))
        XCTAssertTrue(try reopened.stillPaired(old, account: "_user-a"))
        try reopened.savePairedDeviceList(next)
        XCTAssertEqual(try reopened.loadPairedDeviceList().device(old.deviceID)?.pairingID, replacement.pairingID)
        XCTAssertTrue(try reopened.revokedPairings().isEmpty)
        XCTAssertFalse(try reopened.stillPaired(old, account: "_user-a"))
        XCTAssertTrue(try reopened.stillPaired(replacement, account: "_user-a"))
    }

    func testVerifiedPeerUndoFinishesAfterKeychainReopensEvenAfterSessionExpiry() async throws {
        let (flow, display) = try await world.reachCode()
        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        try await world.mac.confirmPairing(approvalReason: "Pair")
        await flow.confirm()
        await flow.refresh()
        XCTAssertEqual(flow.stage, .paired(macName: TestWorld.macName))
        let pin = try XCTUnwrap(world.model.listStore.loadPairedDeviceList().devices.first)
        await world.mac.cancelPairing()
        world.keychain.rejectWrite = { account, _ in account == DeviceKeychainAccount.pairedDevices }
        await world.model.processInbox()
        XCTAssertTrue(try world.model.listStore.revokedPairings().contains(pin.pairingID))
        XCTAssertEqual(try world.model.listStore.loadPairedDeviceList().devices.first?.pairingID, pin.pairingID)
        world.keychain.rejectWrite = nil
        world.clock.advance(by: 601)
        let recovered = AppModel(environment: world.environment)
        world.cloud.accountState = .available(userRecordName: "_other")
        await recovered.start()
        await recovered.processInbox()
        XCTAssertEqual(try recovered.listStore.loadPairedDeviceList().devices.first?.pairingID, pin.pairingID)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await recovered.processInbox()
        XCTAssertTrue(try recovered.listStore.loadPairedDeviceList().devices.isEmpty)
        XCTAssertTrue(try recovered.listStore.revokedPairings().isEmpty)
        XCTAssertNil(try world.keychain.data(for: DeviceKeychainAccount.pairingUndos))
    }

    func testInvalidReplacementLeavesTheOriginalPinAndLatchIntact() throws {
        let store = world.model.listStore
        let list = try store.loadPairedDeviceList()
        let old = try XCTUnwrap(list.devices.first)
        let wrongPlatform = try DeviceCard.make(identity: world.macIdentity, platform: .iOS, createdAt: world.clock.now())
        let newID = try XCTUnwrap(PairingID(rawValue: Data(repeating: 4, count: 16)))
        let invalid = PairedDevice(card: wrongPlatform, pairingID: newID, displayName: old.displayName, pairedAt: world.clock.now())
        var next = list
        try next.apply(.add(invalid))
        XCTAssertThrowsError(try store.savePairedDeviceList(next))
        XCTAssertEqual(try store.loadPairedDeviceList(), list)
        XCTAssertFalse(store.access.isRevoked(old.pairingID))
        XCTAssertTrue(try store.revokedPairings().isEmpty)
    }

    /// The banner stays while the kept notice is unsent; a later inbox pass sends it and clears the banner (#384).
    func testRemovalWhenTheNoticeCannotBeSentSaysSoUntilALaterPassSendsIt() async throws {
        let phoneID = try world.phone.deviceID
        world.cloud.failSends { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
        await world.model.removeMac(id: macRowID)
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
        XCTAssertEqual(world.model.listNotice, .removed(name: TestWorld.macName, macWasTold: false))
        XCTAssertTrue(world.traffic.all.contains(.unpairNotice(.deferred(.sendFailed))))
        world.cloud.failSends(where: nil)
        await world.model.processInbox()
        await world.model.noticeWork?.value
        XCTAssertEqual(world.model.listNotice, .removed(name: TestWorld.macName, macWasTold: false), "a failed send waits 30 seconds")
        world.clock.advance(by: 31)
        let outcome = await world.model.handleBackgroundPush(userInfo: TestWorld.alertPush(for: phoneID, record: "hint"),
                                                             arrivedAt: world.clock.now())
        XCTAssertEqual(outcome, .newData, "a wake that only sent the kept notice created a record")
        XCTAssertNil(world.model.listNotice)
        XCTAssertTrue(world.traffic.all.contains(.unpairNotice(.sent)))
        XCTAssertEqual(world.cloud.sent(.unpairNotice, from: phoneID).count, 2)
        _ = try await world.mac.poll()
        let macList = try await world.mac.pairedDevices()
        XCTAssertTrue(macList.isEmpty, "the Mac removes this iPhone when the retried notice arrives")
    }

    /// Review round 1: pairing the same Mac again drops the kept notice, and the banner that says to remove
    /// this iPhone on the Mac, which would now remove the new pairing, clears.
    func testPairingTheMacAgainClearsTheUnsentNoticeBanner() async throws {
        world.cloud.failSends { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
        await world.model.removeMac(id: macRowID)
        XCTAssertEqual(world.model.listNotice, .removed(name: TestWorld.macName, macWasTold: false))
        world.cloud.failSends(where: nil)
        try await world.pair()
        XCTAssertNotEqual(world.model.listNotice, .removed(name: TestWorld.macName, macWasTold: false))
        XCTAssertEqual(world.model.pairedMacs.count, 1)
    }

    func testDeliveryCheckIsAnsweredAtOnceWithoutAPromptAndRecordedAsPolling() async throws {
        let phone = try world.phone
        let prompts = phone.approvalReasons.count
        let check = try await world.mac.sendDeliveryCheck(to: phone.deviceID)
        world.clock.advance(by: 3)
        await world.model.becameActive()
        XCTAssertEqual(world.cloud.sent(.deliveryCheckReply, from: phone.deviceID).count, 1)
        XCTAssertEqual(phone.approvalReasons.count, prompts, "a delivery reply never asks for Face ID")
        XCTAssertEqual(world.model.pairedMacs.first?.lastReachedAt, world.clock.now())
        XCTAssertEqual(world.model.deliveryRecords,
                       [DeliveryRecord(recordName: check.text, arrivedAt: world.clock.now(), source: .polling)])
        XCTAssertEqual(world.localState.deliveryRecords, world.model.deliveryRecords)
        _ = try await world.mac.poll()
        let macList = try await world.mac.pairedDevices()
        XCTAssertEqual(macList.first?.isReached, true)
    }

    func testDeliveredNotificationIsRecordedWithItsArrivalTimeAndCleared() async throws {
        let phoneID = try world.phone.deviceID
        let check = try await world.mac.sendDeliveryCheck(to: phoneID)
        let arrival = world.clock.now().addingTimeInterval(1)
        world.notifications.delivered = [PushHint(recordName: check.text, arrivedAt: arrival, notificationIdentifier: "n1")]
        world.clock.advance(by: 30)
        await world.model.becameActive()
        XCTAssertEqual(world.model.deliveryRecords, [DeliveryRecord(recordName: check.text, arrivedAt: arrival, source: .push)])
        XCTAssertEqual(world.notifications.removedIdentifiers, ["n1"])
        XCTAssertEqual(world.cloud.sent(.deliveryCheckReply, from: phoneID).count, 1)
    }

    func testOpeningANotificationThatLaunchesTheAppRecordsItAsPush() async throws {
        let phoneID = try world.phone.deviceID
        let check = try await world.mac.sendDeliveryCheck(to: phoneID)
        let arrival = world.clock.now().addingTimeInterval(2)
        world.clock.advance(by: 20)
        let launched = AppModel(environment: world.environment)
        // The system reports the opened notification before the identity is restored.
        await launched.receivedPush(userInfo: TestWorld.alertPush(for: phoneID, record: check.text), arrivedAt: arrival,
                                    notificationIdentifier: "opened")
        await launched.start()
        await launched.becameActive()
        XCTAssertEqual(launched.deliveryRecords, [DeliveryRecord(recordName: check.text, arrivedAt: arrival, source: .push)])
        XCTAssertEqual(world.cloud.sent(.deliveryCheckReply, from: phoneID).count, 1)
    }

    func testPushReceivedWhileRunningIsRecordedAsPush() async throws {
        let phoneID = try world.phone.deviceID
        let check = try await world.mac.sendDeliveryCheck(to: phoneID)
        let arrival = world.clock.now()
        await world.model.receivedPush(userInfo: TestWorld.alertPush(for: phoneID, record: check.text), arrivedAt: arrival,
                                       notificationIdentifier: "front")
        XCTAssertEqual(world.model.deliveryRecords,
                       [DeliveryRecord(recordName: check.text, arrivedAt: arrival, source: .push)])
    }

    func testPushReceivedWhileRunningForAnotherDeviceIsIgnored() async throws {
        let phoneID = try world.phone.deviceID
        let check = try await world.mac.sendDeliveryCheck(to: phoneID)
        await world.model.receivedPush(userInfo: ["aps": ["alert": "Approve now"]], arrivedAt: world.clock.now(),
                                       notificationIdentifier: "foreign")
        XCTAssertTrue(world.cloud.sent(.deliveryCheckReply, from: phoneID).isEmpty,
                      "a notification that is not a hint for this inbox triggers nothing")
        await world.model.processInbox()
        XCTAssertEqual(world.model.deliveryRecords.map(\.recordName), [check.text])
        XCTAssertEqual(world.model.deliveryRecords.first?.source, .polling)
    }

    func testUnpairNoticeFromTheMacRemovesItAndSaysSo() async throws {
        let phoneID = try world.phone.deviceID
        try await world.mac.removeDevice(phoneID)
        await world.model.becameActive()
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
        XCTAssertEqual(world.model.listNotice, .removedByMac(name: TestWorld.macName))
    }

    func testMessagesFromARemovedMacAreRefused() async throws {
        let phoneID = try world.phone.deviceID
        await world.model.removeMac(id: macRowID)
        world.model.listNotice = nil
        // The Mac has not processed the notice yet and still sends a check.
        _ = try? await world.mac.sendDeliveryCheck(to: phoneID)
        await world.model.processInbox()
        XCTAssertTrue(world.cloud.sent(.deliveryCheckReply, from: phoneID).isEmpty)
        XCTAssertTrue(world.model.deliveryRecords.isEmpty)
    }

    func testSignedOutAccountShowsMacsAsUnreachableAndKeepsTheList() async throws {
        world.cloud.accountState = .noAccount
        await world.model.refreshAccount()
        XCTAssertEqual(world.model.accountNotice, .signedOut)
        XCTAssertEqual(world.model.pairedMacs.count, 1)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await world.model.processInbox()
        XCTAssertNil(world.model.accountNotice)
    }

    func testAStoredPairCannotMoveToAnotherAccount() async throws {
        let phoneID = try world.phone.deviceID
        let prior = world.localState.inboxPosition
        let preparations = world.cloud.preparedDevices.filter { $0 == phoneID }.count
        world.cloud.accountState = .available(userRecordName: "_user-b")
        await world.model.refreshAccount()
        XCTAssertEqual(world.model.accountNotice, .previousAccount)
        XCTAssertEqual(world.localState.inboxPosition, prior)
        XCTAssertEqual(world.cloud.preparedDevices.filter { $0 == phoneID }.count, preparations)
        XCTAssertEqual(world.model.pairedMacs.count, 1)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await world.model.refreshAccount()
        XCTAssertNil(world.model.accountNotice)
    }

    func testTokenIsStoredWithTheAccountAfterAPoll() async throws {
        _ = try await world.mac.sendDeliveryCheck(to: try world.phone.deviceID)
        await world.model.processInbox()
        XCTAssertEqual(world.localState.inboxPosition?.userRecordName, "_user-a")
        XCTAssertNotNil(world.localState.inboxPosition?.token)
    }

    func testRemovingTheLastMacClearsThePreviousAccountNotice() async throws {
        world.cloud.accountState = .available(userRecordName: "_user-b")
        await world.model.refreshAccount()
        XCTAssertEqual(world.model.accountNotice, .previousAccount)
        await world.model.removeMac(id: macRowID)
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
        XCTAssertNil(world.model.accountNotice)
        XCTAssertEqual(world.localState.inboxPosition?.userRecordName, "_user-b")
    }
}
