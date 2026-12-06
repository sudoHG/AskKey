@testable import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

final class IdentityMigrationTests: XCTestCase {
    @MainActor
    func testPhoneImportsOldPairAndUpgradesWithoutAnyPrompt() async throws {
        let w = TestWorld(), mac = SoftwareIdentity()
        let made = try w.identities.create()
        let phone = try XCTUnwrap(made.identity as? SoftwareIdentity)
        let blobs = made.blobs
        w.localState.inboxPosition = InboxPosition(userRecordName: "_user-a", token: Data([99]))
        let pair = PairingID(rawValue: Data(repeating: 4, count: 16))!
        func oldEntry(_ identity: SoftwareIdentity, _ role: DevicePlatform) throws -> PairedDevice {
            let card = try DeviceCard(bytes: identity.oldCard(platform: role), legacy: true)
            var entry = PairedDevice(card: card, pairingID: pair, displayName: "Local name", pairedAt: w.clock.now())
            entry.isApprover = true
            return entry
        }
        let oldMac = try oldEntry(mac, .macOS)
        try w.keychain.setData(blobs.message, for: DeviceKeychainAccount.messageKey)
        try w.keychain.setData(blobs.agreement, for: DeviceKeychainAccount.agreementKey)
        try w.keychain.setData(blobs.approval, for: DeviceKeychainAccount.approvalKey)
        try w.keychain.setData(PairedDeviceList(devices: [oldMac]).serialized(), for: DeviceKeychainAccount.pairedDevices)
        let owner = try XCTUnwrap(mac.makeBlobs(platform: .macOS).hybrid?.card)
        let store = InMemoryListStore(owner: owner)
        try store.savePairedDeviceList(PairedDeviceList(devices: [oldEntry(phone, .iOS)]))
        let messenger = DeviceMessenger(identity: mac, platform: .macOS, registry: PairedDeviceRegistry(store: store),
                                        transport: w.cloud.transport(for: mac.deviceID), clock: w.clock, upgradeAccess: .init(enabled: true))
        func pollPhone() async {
            await w.model.processInbox()
            if let current = w.model.services?.messenger {
                for task in await current.upgradeRetryTasks.values { await task.value }
            }
        }
        func pollMac() async throws {
            _ = try await messenger.poll()
            for task in await messenger.upgradeRetryTasks.values { await task.value }
        }
        // Any Face ID prompt would fail: the upgrade must not ask for one.
        phone.approvalBehavior = .cancel
        await w.model.start()
        XCTAssertEqual(try w.model.listStore.loadPairedDeviceList().listAccount, "_user-a")
        XCTAssertEqual(w.localState.inboxPosition, InboxPosition(userRecordName: "_user-a", token: nil))
        await pollPhone()
        XCTAssertEqual(w.model.pairedMacs.first?.upgradeStatus, .updateMac)
        try await pollMac()
        await pollPhone()
        XCTAssertEqual(w.model.pairedMacs.first?.phase, .ready)
        XCTAssertEqual(w.model.pairedMacs.first?.upgradeStatus, .finishing)
        XCTAssertFalse(try XCTUnwrap(w.model.pairedMacs.first).isApprover)
        let firstReady = try XCTUnwrap(w.cloud.sent(.upgradeReady, from: phone.deviceID).last)
        // The Mac does not fetch within the Ready's ten minutes; the next foreground reseals it.
        w.clock.advance(by: 601)
        await w.model.becameActive()
        if let current = w.model.services?.messenger {
            for task in await current.upgradeRetryTasks.values { await task.value }
        }
        let resealed = try XCTUnwrap(w.cloud.sent(.upgradeReady, from: phone.deviceID).last)
        XCTAssertNotEqual(resealed.recordName, firstReady.recordName)
        try await pollMac()
        w.cloud.failSends { $0.kind == Int64(MessageKind.upgradeAcknowledgement.rawValue) }
        await pollPhone()
        XCTAssertEqual(w.model.pairedMacs.first?.phase, .active)
        XCTAssertNil(w.model.pairedMacs.first?.upgradeStatus)
        XCTAssertNotNil(w.model.upgradePollTask, "the last active peer still owes an acknowledgement")
        // No duplicate Commit or creation push arrives to drive the retry.
        let commits = w.cloud.records(in: phone.deviceID).filter { $0.kind == Int64(MessageKind.upgradeCommit.rawValue) }
        try await w.cloud.transport(for: phone.deviceID).deleteMessages(commits.map(\.recordName), from: phone.deviceID, permit: DeviceUpgradeAccess(enabled: true).permit())
        w.clock.advance(by: 31)
        await pollPhone()
        XCTAssertNotNil(w.model.upgradePollTask, "a failed acknowledgement keeps its scheduled retry")
        XCTAssertFalse(w.cloud.sent(.upgradeAcknowledgement, from: phone.deviceID).isEmpty)
        w.cloud.failSends(where: nil)
        w.clock.advance(by: 31)
        await pollPhone()
        await w.model.refreshList()
        XCTAssertNil(w.model.upgradePollTask)
        try await pollMac()
        XCTAssertTrue(try XCTUnwrap(w.model.pairedMacs.first).isApprover)
        XCTAssertEqual(try store.loadPairedDeviceList().device(phone.deviceID)?.phase, .active)
        XCTAssertTrue(phone.approvalReasons.isEmpty)
        XCTAssertFalse(w.model.isAuthenticating)
        let steps = w.traffic.all.filter {
            if case .upgradePhaseChanged = $0 { return true }
            return false
        }
        XCTAssertEqual(steps, [.upgradePhaseChanged(from: .legacy, to: .ready), .upgradePhaseChanged(from: .ready, to: .active)])
    }

    /// ADR 0015: a poll that finds device traffic closed checks the account, and logs
    /// by reason only when that leaves traffic closed and the inbox unfetched.
    @MainActor
    func testAPollThatFindsTrafficClosedChecksTheAccountAndLogsTheSkip() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        await w.model.processInbox()
        XCTAssertFalse(w.traffic.all.contains(.pollSkippedGateClosed))
        // Traffic closes behind the model while iCloud cannot answer.
        w.cloud.accountState = .temporarilyUnavailable
        w.model.deviceAccess.invalidateAccount()
        XCTAssertEqual(w.traffic.all.last, .gateClosed(.accountCheck))
        await w.model.processInbox()
        XCTAssertEqual(w.traffic.all.filter { $0 == .pollSkippedGateClosed }.count, 1)
        await w.model.processInbox()
        XCTAssertEqual(w.traffic.all.filter { $0 == .pollSkippedGateClosed }.count, 2, "each skipped poll says so")
        w.cloud.accountState = .available(userRecordName: "_user-a")
        await w.model.processInbox()
        XCTAssertEqual(w.traffic.all.last, .gateReopened)
        XCTAssertNil(w.model.accountNotice)
        XCTAssertEqual(w.traffic.all.filter { $0 == .pollSkippedGateClosed }.count, 2)
    }

    @MainActor
    func testFirstInboxPollAfterSetupPublishesForVerifiedAccount() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        try addLegacyMac(to: w)
        let phone = try w.phone
        await w.model.processInbox()
        let messenger = try XCTUnwrap(w.model.services?.messenger)
        for task in await messenger.upgradeRetryTasks.values { await task.value }
        XCTAssertEqual(w.cloud.sent(.cardPublication, from: phone.deviceID).count, 1)
        XCTAssertEqual(w.model.stage, .ready)
    }

    @MainActor
    private func addLegacyMac(to w: TestWorld) throws {
        let phone = try w.phone
        let oldMac = try DeviceCard(bytes: SoftwareIdentity().oldCard(platform: .macOS), legacy: true)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 7, count: 16)))
        var list = try w.model.listStore.loadPairedDeviceList()
        try list.apply(.add(PairedDevice(card: oldMac, pairingID: pair, displayName: "Mac", pairedAt: w.clock.now())))
        try w.keychain.setData(list.serialized(owner: phone.frozenCard), for: DeviceKeychainAccount.pairedDevices)
    }

    @MainActor
    func testUnusablePublicationKeyDuringRetryOffersReset() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        try addLegacyMac(to: w)
        let phone = try w.phone
        phone.isUnusable = true
        await w.model.processInbox()
        XCTAssertEqual(w.model.stage, .unusableIdentity)
        XCTAssertTrue(w.cloud.sent(.cardPublication, from: phone.deviceID).isEmpty)
        XCTAssertNotNil(try w.keychain.data(for: DeviceKeychainAccount.identity))
    }

    @MainActor
    func testMigrationDropsUnfinishedHistoryAndPreservesFinishedOutcomeOnRetry() async throws {
        let w = TestWorld()
        let blobs = try w.identities.create().blobs
        for (name, handle) in [(DeviceKeychainAccount.messageKey, blobs.message), (DeviceKeychainAccount.agreementKey, blobs.agreement),
                               (DeviceKeychainAccount.approvalKey, blobs.approval)] { try w.keychain.setData(handle, for: name) }
        try w.keychain.setData(PairedDeviceList().serialized(), for: DeviceKeychainAccount.pairedDevices)
        w.localState.inboxPosition = InboxPosition(userRecordName: "_user-a", token: nil)
        let now = w.clock.now()
        var open = TestWorld.historyEntry(endedAt: now)
        open.endedAt = nil
        let finished = TestWorld.historyEntry(endedAt: now.addingTimeInterval(-60), closed: .fixture(.decidedOnMac))
        let expired = TestWorld.historyEntry(endedAt: now.addingTimeInterval(-StoredHistory.retention))
        try w.storeHistory([open, finished, expired])
        try w.approvalStore.saveApprovals(Data("legacy requests".utf8))
        w.historyFiles.writesFail = true
        await w.model.start()
        XCTAssertEqual(w.model.stage, .welcome)
        XCTAssertNotNil(w.approvalStore.storedData)
        XCTAssertEqual(try w.model.keychain.installedItem()?.installed, false)
        w.historyFiles.writesFail = false
        await w.model.runWelcomeChecks()
        XCTAssertEqual(w.model.stage, .ready)
        XCTAssertEqual(w.model.history, [finished])
        XCTAssertNil(w.approvalStore.storedData)
        await w.model.processInbox()
        XCTAssertEqual(w.storedHistory?.entries, [finished])
        let reopened = await w.relaunch()
        XCTAssertEqual(reopened.history, [finished])
    }

    func testInvalidAccountInLegacyCacheDoesNotBlockInstallation() throws {
        let blobs = try SoftwareIdentity().makeBlobs(platform: .iOS)
        for account in ["", "bad\nname", String(repeating: "x", count: 257)] {
            let store = InMemoryKeychain()
            for (name, handle) in [(DeviceKeychainAccount.messageKey, blobs.message), (DeviceKeychainAccount.agreementKey, blobs.agreement),
                                   (DeviceKeychainAccount.approvalKey, blobs.approval)] { try store.setData(handle, for: name) }
            try store.setData(PairedDeviceList().serialized(), for: DeviceKeychainAccount.pairedDevices)
            _ = try IdentityKeychain(store: store).install(blobs, legacyAccount: account, verify: { _ in }, discardOldMessages: {})
            XCTAssertNil(try PairedDeviceListKeychainStore(store: store).loadPairedDeviceList().listAccount)
        }
    }

    func testEveryInterruptedInstallationResumesWithTheSameCardAndPins() throws {
        enum Stop: Error { case powerLoss }
        let identity = SoftwareIdentity()
        let blobs = try identity.makeBlobs(platform: .iOS)
        let legacy = DeviceIdentityKeyBlobs(message: blobs.message, agreement: blobs.agreement, approval: blobs.approval)
        var boundary = 1
        while true {
            let store = InMemoryKeychain()
            let keys = IdentityKeychain(store: store)
            try store.setData(legacy.message, for: DeviceKeychainAccount.messageKey)
            try store.setData(legacy.agreement, for: DeviceKeychainAccount.agreementKey)
            try store.setData(legacy.approval, for: DeviceKeychainAccount.approvalKey)
            try store.setData(Data(#"{"version":2,"devices":[]}"#.utf8), for: DeviceKeychainAccount.pairedDevices)
            var step = 0
            store.afterMutation = {
                step += 1
                if step == boundary { throw Stop.powerLoss }
            }
            do {
                _ = try keys.install(blobs, legacyAccount: "_user-a", verify: { XCTAssertEqual($0, blobs) }, discardOldMessages: {})
                break
            } catch Stop.powerLoss {}
            store.afterMutation = nil
            let reopened = IdentityKeychain(store: store)
            XCTAssertEqual(try reopened.install(blobs, legacyAccount: "_user-a",
                                                verify: { XCTAssertEqual($0, blobs) }, discardOldMessages: {}), blobs)
            XCTAssertEqual(try reopened.installedItem()?.installed, true)
            let list = try PairedDeviceListKeychainStore(store: store).loadPairedDeviceList()
            XCTAssertTrue(list.devices.isEmpty)
            XCTAssertEqual(list.listAccount, "_user-a")
            XCTAssertEqual(store.accounts, [DeviceKeychainAccount.identity, DeviceKeychainAccount.pairedDevices])
            boundary += 1
        }
        XCTAssertGreaterThan(boundary, 6)
    }
}
