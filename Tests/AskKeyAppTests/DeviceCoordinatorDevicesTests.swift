import AskKeyDevicesTestSupport
import AskKeyTestSupport
import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Delivery checks, removal, the iCloud account, the unusable identity, push
/// hints and local erase in the Mac's device services (ADR 0013).
@MainActor
final class DeviceCoordinatorDevicesTests: AskKeyAppTestCase {
    private var harness: DeviceCoordinatorHarness!

    override func setUp() async throws {
        harness = try DeviceCoordinatorHarness()
        await harness.coordinator.launch()
    }

    override func tearDown() async throws {
        try harness?.close()
        harness = nil
    }

    func testMacThatNeverPairedMakesNoCloudKitRequest() async throws {
        await harness.coordinator.devicesOpened()
        await harness.coordinator.refresh()
        XCTAssertEqual(harness.backend.accountChecks, 0)
        XCTAssertTrue(harness.backend.preparedInboxes.isEmpty)
        XCTAssertTrue(harness.transport.sentEnvelopes.isEmpty)
        XCTAssertEqual(harness.coordinator.account, .unknown)
    }

    func testDeliveryCheckUpdatesLastReached() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        guard case .reached(let first) = try XCTUnwrap(coordinator.devices.first).reachability else {
            return XCTFail("the first delivery check reached the iPhone")
        }
        harness.clock.advance(by: 120)
        await coordinator.sendDeliveryCheck(to: harness.phone.deviceID)
        guard case .pending = try XCTUnwrap(coordinator.devices.first).lastDeliveryCheck else {
            return XCTFail("the check is pending until the reply")
        }
        try await harness.phone.poll()
        await coordinator.refresh()
        let row = try XCTUnwrap(coordinator.devices.first)
        guard case .replied = row.lastDeliveryCheck, case .reached(let latest) = row.reachability else {
            return XCTFail("the reply updates the device")
        }
        XCTAssertEqual(latest.timeIntervalSince(first), 120, accuracy: 1)
    }

    func testRemovalRefusesLaterMessagesAtOnceAndDeliversAnUnpairNotice() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let mac = try XCTUnwrap(harness.macDeviceID)
        let outcome1 = await coordinator.removeDevice(harness.phone.deviceID)
        XCTAssertTrue(outcome1)
        XCTAssertTrue(coordinator.devices.isEmpty)
        XCTAssertEqual(harness.macSent(.unpairNotice).count, 1)

        // The iPhone still lists the Mac and sends before it reads the notice.
        try await harness.phone.messenger.sendDeliveryCheck(to: mac)
        await coordinator.refresh()
        XCTAssertTrue(harness.script.loggedEvents.contains(.messageRefused(.unknownSender)))
        XCTAssertTrue(coordinator.devices.isEmpty)

        try await harness.phone.poll()
        let phoneList = try await harness.phone.pairedDevices()
        XCTAssertTrue(phoneList.isEmpty, "the iPhone removed the Mac after the notice")
    }

    /// A notice that cannot go out is logged by reason, kept, and sent by a later poll, which clears the issue.
    func testAnUnsentUnpairNoticeIsLoggedRetriedAndThenClearsTheIssue() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        harness.transport.failNextSends(with: [.networkUnavailable])
        let removed = await coordinator.removeDevice(harness.phone.deviceID)
        XCTAssertTrue(removed)
        XCTAssertEqual(coordinator.lastIssue, .unpairNoticeNotSent)
        XCTAssertTrue(harness.script.loggedEvents.contains(.unpairNotice(.deferred(.sendFailed))))
        XCTAssertEqual(try harness.library.vault.storedPairedDeviceList().unpairNotices.count, 1)
        await coordinator.refresh()
        await coordinator.unpairNoticeTask?.value
        XCTAssertEqual(coordinator.lastIssue, .unpairNoticeNotSent, "a failed send waits 30 seconds")
        harness.clock.advance(by: 31)
        await coordinator.refresh()
        await coordinator.unpairNoticeTask?.value
        XCTAssertNil(coordinator.lastIssue)
        XCTAssertTrue(harness.script.loggedEvents.contains(.unpairNotice(.sent)))
        XCTAssertEqual(try harness.library.vault.storedPairedDeviceList().unpairNotices, [])
        try await harness.phone.poll()
        let phoneList = try await harness.phone.pairedDevices()
        XCTAssertTrue(phoneList.isEmpty, "the iPhone removed the Mac after the retried notice")
    }

    /// Review round 1: a fetch that fails does not hold back the kept notice.
    func testAKeptUnpairNoticeGoesOutAfterAFailedFetch() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        harness.transport.failNextSends(with: [.networkUnavailable])
        _ = await coordinator.removeDevice(harness.phone.deviceID)
        harness.clock.advance(by: 31)
        harness.transport.failNextZoneFetches(with: [.serviceUnavailable])
        await coordinator.refresh()
        await coordinator.unpairNoticeTask?.value
        XCTAssertTrue(harness.script.loggedEvents.contains(.pollFailed))
        XCTAssertTrue(harness.script.loggedEvents.contains(.unpairNotice(.sent)))
        XCTAssertNil(coordinator.lastIssue)
    }

    /// Review round 1: pairing the same iPhone again drops the kept notice, and the issue that says to remove
    /// this Mac on the iPhone, which would now remove the new pairing, clears.
    func testPairingTheIPhoneAgainClearsTheUnsentNoticeIssue() async throws {
        try await harness.pairPhone()
        harness.transport.failNextSends(with: [.networkUnavailable])
        _ = await harness.coordinator.removeDevice(harness.phone.deviceID)
        XCTAssertEqual(harness.coordinator.lastIssue, .unpairNoticeNotSent)
        try await harness.pairPhone()
        XCTAssertNil(harness.coordinator.lastIssue)
        XCTAssertEqual(try harness.library.vault.storedPairedDeviceList().unpairNotices, [])
    }

    /// Review round 3: a notice save that stalls holds back no later poll; the next refresh still fetches
    /// and processes the iPhone's message.
    func testAStalledUnpairNoticeHoldsBackNoLaterPoll() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        harness.transport.failNextSends(with: [.networkUnavailable])
        _ = await coordinator.removeDevice(harness.phone.deviceID)
        harness.clock.advance(by: 31)
        let gate = StallGate()
        defer { gate.open() }
        harness.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.unpairNotice.rawValue) { await gate.wait() } }
        await coordinator.refresh()
        XCTAssertNotNil(coordinator.unpairNoticeTask, "the notice save is still out")
        let mac = try XCTUnwrap(harness.macDeviceID)
        try await harness.phone.messenger.sendDeliveryCheck(to: mac)
        await coordinator.refresh()
        XCTAssertTrue(harness.script.loggedEvents.contains(.messageRefused(.unknownSender)), "the later poll ran")
        gate.open()
        await coordinator.unpairNoticeTask?.value
        XCTAssertNil(coordinator.lastIssue)
    }

    /// Review round 4: services stopping and opening again for the same identity keep the tracked removal,
    /// so the retry after reopening still clears the warning.
    func testTheUnsentNoticeIssueClearsAfterServicesReopenForTheSameIdentity() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        harness.transport.failNextSends(with: [.networkUnavailable])
        _ = await coordinator.removeDevice(harness.phone.deviceID)
        XCTAssertEqual(coordinator.lastIssue, .unpairNoticeNotSent)
        coordinator.stopServices()
        await coordinator.devicesOpened()
        await coordinator.unpairNoticeTask?.value
        XCTAssertTrue(harness.script.loggedEvents.contains(.unpairNotice(.sent)))
        XCTAssertNil(coordinator.lastIssue)
    }

    func testRemovalAndRenamingNeedTheManagementSession() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let row = try XCTUnwrap(coordinator.devices.first)
        harness.script.managementActive = false
        let outcome2 = await coordinator.removeDevice(row.id)
        XCTAssertFalse(outcome2)
        let outcome3 = await coordinator.renameDevice(row, to: "Renamed")
        XCTAssertFalse(outcome3)
        XCTAssertEqual(coordinator.lastIssue, .managementRequired)
        XCTAssertEqual(coordinator.devices.map(\.displayName), ["Synthetic Phone"])
        harness.script.managementActive = true
        let outcome4 = await coordinator.renameDevice(row, to: "Renamed Phone")
        XCTAssertTrue(outcome4)
        XCTAssertEqual(coordinator.devices.map(\.displayName), ["Renamed Phone"])
    }

    func testFailedRenameAndRemovalLogTheKeychainStatus() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let row = try XCTUnwrap(coordinator.devices.first)
        // errSecInvalidOwnerEdit, which an item written under another
        // bundle name gave (#368).
        harness.library.keys.deviceSaveFailure = AppKeyStoreError.securityFailure(-25244)
        let renamed = await coordinator.renameDevice(row, to: "Renamed Phone")
        XCTAssertFalse(renamed)
        XCTAssertEqual(coordinator.lastIssue, .actionFailed)
        XCTAssertNil(coordinator.services)
        harness.library.keys.deviceSaveFailure = nil
        await coordinator.devicesOpened()
        harness.library.keys.deviceSaveFailure = AppKeyStoreError.securityFailure(-25244)
        let removed = await coordinator.removeDevice(row.id)
        XCTAssertFalse(removed)
        XCTAssertEqual(coordinator.lastIssue, .actionFailed)
        let failures = harness.script.loggedEvents.filter {
            switch $0 {
            case .renameFailed, .removalFailed: return true
            default: return false
            }
        }
        XCTAssertEqual(failures, [.renameFailed("AppKeyStoreError.securityFailure(-25244)"),
                                  .removalFailed("AppKeyStoreError.securityFailure(-25244)")])
        XCTAssertNil(coordinator.services)

        harness.library.keys.deviceSaveFailure = nil
        await coordinator.devicesOpened()
        XCTAssertEqual(coordinator.devices.map(\.displayName), ["Synthetic Phone"])
        let retried = await coordinator.removeDevice(row.id)
        XCTAssertTrue(retried)
        XCTAssertTrue(coordinator.devices.isEmpty)
    }

    func testListChangePreparedBeforeARemovalOrANewPairingDoesNotApply() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let stale = try XCTUnwrap(coordinator.devices.first)
        let outcome5 = await coordinator.removeDevice(stale.id)
        XCTAssertTrue(outcome5)
        let outcome6 = await coordinator.renameDevice(stale, to: "Late Rename")
        XCTAssertFalse(outcome6)
        XCTAssertEqual(coordinator.lastIssue, .deviceNotFound)
        XCTAssertTrue(coordinator.devices.isEmpty, "the removed device is not restored")

        try await harness.phone.poll()
        try await harness.pairPhone()
        let current = try XCTUnwrap(coordinator.devices.first)
        XCTAssertNotEqual(current.pairingID, stale.pairingID)
        let outcome7 = await coordinator.renameDevice(stale, to: "Late Rename")
        XCTAssertFalse(outcome7)
        XCTAssertEqual(coordinator.devices.map(\.displayName), ["Synthetic Phone"])
    }

    func testAccountChangeMarksDevicesUnreachableAlsoWhenItHappenedWhileTheAppWasNotRunning() async throws {
        try await harness.pairPhone()
        guard case .reached = try XCTUnwrap(harness.coordinator.devices.first).reachability else {
            return XCTFail("reached before the change")
        }

        harness.backend.accountState = .available(userRecordName: "_synthetic-account-2")
        await harness.coordinator.accountMayHaveChanged()
        XCTAssertEqual(harness.coordinator.account, .accountChanged)
        XCTAssertEqual(harness.coordinator.devices.map(\.reachability), [.unreachable])
        XCTAssertTrue(harness.script.loggedEvents.contains(.accountChanged))
        await harness.coordinator.startPairing()
        XCTAssertEqual(harness.coordinator.pairing, .failed(.accountUnavailable(.accountChanged)))

        // The App was not running when the account changed.
        await harness.relaunch()
        XCTAssertEqual(harness.coordinator.account, .accountChanged)
        XCTAssertEqual(harness.coordinator.devices.map(\.reachability), [.unreachable])
        XCTAssertEqual(harness.coordinator.devices.count, 1, "the list is kept")

        harness.backend.accountState = .noAccount
        await harness.coordinator.accountMayHaveChanged()
        XCTAssertEqual(harness.coordinator.account, .noAccount)
        XCTAssertEqual(harness.coordinator.devices.map(\.reachability), [.unreachable])

        // Signing back in to the account the devices were paired in.
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-1")
        await harness.relaunch()
        XCTAssertEqual(harness.coordinator.account, .available)
        guard case .reached = try XCTUnwrap(harness.coordinator.devices.first).reachability else {
            return XCTFail("reachable again in the original account")
        }
    }

    func testAccountChangeWithAnEmptyListAdoptsTheNewAccount() async throws {
        try await harness.pairPhone()
        let outcome8 = await harness.coordinator.removeDevice(harness.phone.deviceID)
        XCTAssertTrue(outcome8)
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-2")
        await harness.coordinator.accountMayHaveChanged()
        XCTAssertEqual(harness.coordinator.account, .available)
        XCTAssertEqual(try harness.library.vault.storedPairedDeviceList().listAccount, "_synthetic-account-2")
    }

    func testPairedMacRestoresApproverWithMissingDamagedOrConflictingInboxCache() async throws {
        try await harness.pairPhone()
        let peer = try XCTUnwrap(harness.coordinator.devices.first)
        let vault = harness.library.vault
        let cache = vault.libraryDirectory.appendingPathComponent("device-inbox.json")
        for bytes in [nil, Data("{".utf8), Data(#"{"listAccount":"other","inboxToken":"AQ==","tokenAccount":"other"}"#.utf8)] {
            if let bytes { try bytes.write(to: cache) } else { try FileManager.default.removeItem(at: cache) }
            await harness.relaunch()
            XCTAssertEqual(harness.coordinator.availability, .ready)
            XCTAssertEqual(harness.coordinator.account, .available)
            XCTAssertEqual(harness.coordinator.devices.first?.pairingID, peer.pairingID)
            XCTAssertNotNil(vault.approvalRequests.activeApproverGeneration(pairingID: peer.pairingID.rawValue))
            XCTAssertEqual(try vault.storedPairedDeviceList().listAccount, "_synthetic-account-1")
        }
    }

    func testStartupDiscardsEvenAMatchingAccountToken() async throws {
        try await harness.pairPhone()
        let account = "_synthetic-account-1"
        let vault = harness.library.vault
        try vault.saveDeviceInboxState(DeviceInboxState(inboxToken: Data([99]), tokenAccount: account))
        let coordinator = harness.coordinator
        coordinator.stop()
        let opened = await coordinator.openStoredServices()
        XCTAssertTrue(opened)
        await coordinator.refreshAccount()
        let token = await coordinator.services?.messenger.inboxToken
        XCTAssertEqual(coordinator.account, .available)
        XCTAssertNil(token)
    }

    func testPlantedKeyItemsAreRefusedAndOfferTheReset() async throws {
        try await harness.pairPhone()
        // Another App replaced a key item with a blob of its own.
        let restoresBefore = harness.backend.restoredIdentities.count
        harness.library.keys.deviceItems[.identityV2] = try harness.backend.createIdentity().blobs.message
        await harness.relaunch()
        XCTAssertEqual(harness.coordinator.availability, .identityUnusable)
        XCTAssertFalse(harness.coordinator.hasIdentity)
        XCTAssertEqual(harness.backend.restoredIdentities.count, restoresBefore, "the planted blob was never restored")
        let reset = await harness.coordinator.resetIdentity()
        XCTAssertTrue(reset)
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty)
        XCTAssertTrue(harness.backend.removedInboxes.isEmpty)
    }

    func testAnOlderAccountAnswerDoesNotOverwriteANewerAccountChange() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let gate = AccountGate()
        let before = harness.backend.accountChecks
        harness.backend.accountAnswerGate = { await gate.wait() }
        let older = Task { await coordinator.accountMayHaveChanged() }
        let backend = harness.backend
        try await harness.waitUntil { backend.accountChecks > before }

        // The account changes while the older check is still out.
        harness.backend.accountAnswerGate = nil
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-2")
        await coordinator.accountMayHaveChanged()
        XCTAssertEqual(coordinator.account, .accountChanged)

        gate.release()
        await older.value
        XCTAssertEqual(coordinator.account, .accountChanged, "the older answer describes the old account")
        XCTAssertEqual(coordinator.devices.map(\.reachability), [.unreachable])
    }

    func testUnusableIdentityAtLaunchOffersTheResetThatDeletesKeysAndList() async throws {
        try await harness.pairPhone()
        harness.backend.restoreFails = true
        await harness.relaunch()
        let coordinator = harness.coordinator
        XCTAssertEqual(coordinator.availability, .identityUnusable)
        await coordinator.startPairing()
        XCTAssertEqual(coordinator.pairing, .failed(.identityUnusable), "pairing waits for the reset")

        harness.script.managementActive = false
        let outcome9 = await coordinator.resetIdentity()
        XCTAssertFalse(outcome9)
        XCTAssertEqual(harness.script.pushUnregistrations, 0)
        harness.script.managementActive = true
        let outcome10 = await coordinator.resetIdentity()
        XCTAssertTrue(outcome10)
        XCTAssertEqual(coordinator.availability, .ready)
        XCTAssertFalse(coordinator.hasIdentity)
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty)
        XCTAssertEqual(harness.script.pushUnregistrations, 1, "the reset unregisters from pushes")

        harness.backend.restoreFails = false
        let registrations = harness.script.pushRegistrations
        await coordinator.startPairing()
        guard case .showingQRCode = coordinator.pairing else { return XCTFail("a new identity can pair") }
        XCTAssertEqual(harness.script.pushRegistrations, registrations + 1, "the new identity registers again")
        await coordinator.cancelPairing()
    }

    func testKeyThatStopsWorkingOffersTheResetWhichAlsoDeletesTheInbox() async throws {
        try await harness.pairPhone()
        await harness.relaunch()
        let mac = try XCTUnwrap(harness.macDeviceID)
        try XCTUnwrap(harness.backend.restoredIdentities.last).isUnusable = true
        try await harness.phone.messenger.sendDeliveryCheck(to: mac)
        await harness.coordinator.refresh()
        XCTAssertEqual(harness.coordinator.availability, .identityUnusable)
        XCTAssertTrue(harness.script.loggedEvents.contains(.identityUnusable))

        let gate = AccountGate()
        harness.backend.afterInboxRemoval = { await gate.wait() }
        let coordinator = harness.coordinator
        let reset = Task { await coordinator.resetIdentity() }
        try await harness.waitUntil { self.harness.backend.removedInboxes == [mac] }
        XCTAssertEqual(Set(harness.library.keys.deviceItems.keys), [.resetIntent])
        gate.release()
        let outcome11 = await reset.value
        XCTAssertTrue(outcome11)
        XCTAssertEqual(harness.backend.removedInboxes, [mac])
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty)
        XCTAssertEqual(try harness.library.vault.loadDeviceInboxState(), DeviceInboxState())
    }

    func testPushHintOnlyMakesTheMacFetchItsOwnInbox() async throws {
        try await harness.pairPhone()
        let mac = try XCTUnwrap(harness.macDeviceID)
        try await harness.phone.messenger.sendDeliveryCheck(to: mac)

        harness.coordinator.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: harness.phone.deviceID))
        harness.coordinator.handleRemoteNotification(["aps": ["content-available": 1]])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(harness.coordinator.pollTask, "no poll started")
        XCTAssertEqual(harness.transport.records(in: mac).count, 1, "a hint for another inbox does nothing")

        harness.coordinator.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: mac))
        let transport = harness.transport
        try await harness.waitUntil { transport.records(in: mac).isEmpty }
        XCTAssertTrue(harness.transport.records(in: mac).isEmpty, "the hint made the Mac fetch and process")
    }

    func testPollProtectsQRDuringSendAndRestartCleansItUp() async throws {
        let gate = AccountGate()
        let coordinator = harness.coordinator
        harness.backend.afterSend = { await gate.wait() }
        let starting = Task { await coordinator.startPairing() }
        try await harness.waitUntil { !self.harness.macSent(.cardPublication).isEmpty }
        let publication = try XCTUnwrap(harness.macSent(.cardPublication).first)
        let vault = harness.library.vault
        XCTAssertEqual(try vault.loadDeviceInboxState().pendingPublications, [publication.recordName])
        let mac = try XCTUnwrap(harness.macDeviceID)
        let token = try vault.loadDeviceInboxState().inboxToken
        await coordinator.refresh()
        XCTAssertEqual(harness.transport.records(in: mac), [publication])
        XCTAssertEqual(try vault.loadDeviceInboxState().inboxToken, token)
        gate.release()
        await starting.value
        guard case .showingQRCode(let text, _) = coordinator.pairing else { return XCTFail("expected a published QR") }
        XCTAssertEqual(try PairingQRPayload(text: text).sessionID.description, publication.recordName)
        // Even a saved token beyond the record cannot orphan it after losing the QR secret.
        let changes = try await harness.transport.fetchInboxChanges(of: mac, since: nil)
        coordinator.saveToken(changes.newToken, account: "_synthetic-account-1")
        await harness.relaunch()
        XCTAssertTrue(harness.transport.records(in: mac).isEmpty)
        XCTAssertNil(try vault.loadDeviceInboxState().pendingPublications)
    }

    func testLaunchProcessesIncomingMessagesAndKeepsTheInboxToken() async throws {
        try await harness.pairPhone()
        let mac = try XCTUnwrap(harness.macDeviceID)
        try await harness.phone.messenger.sendDeliveryCheck(to: mac)
        await harness.relaunch()
        XCTAssertTrue(harness.transport.records(in: mac).isEmpty, "launch processed the inbox")
        let state = try harness.library.vault.loadDeviceInboxState()
        XCTAssertNotNil(state.inboxToken)
        XCTAssertEqual(state.tokenAccount, "_synthetic-account-1")
        XCTAssertNil(state.listAccount)
        XCTAssertEqual(try harness.library.vault.storedPairedDeviceList().listAccount, "_synthetic-account-1")
        XCTAssertGreaterThanOrEqual(harness.backend.preparedInboxes.filter { $0 == mac }.count, 2,
                                    "each launch prepares the inbox in the current account")
    }

    /// #330: a refresh that comes after the running poll's last check for
    /// another request, but before that poll is cleared, polls again.
    func testRefreshAsThePreviousPollFinishesPollsAgain() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let gate = AccountGate()
        let fetches = FetchCount()
        harness.backend.beforeFetch = {
            fetches.increment()
            await gate.wait()
        }
        let first = Task { await coordinator.refresh() }
        try await harness.waitUntil { fetches.value == 1 }
        let running = try XCTUnwrap(coordinator.pollTask)
        gate.release()
        // Joined after `first`, so this resumes as soon as the poll's loop
        // has exited, before `first` does.
        await running.value
        XCTAssertNil(coordinator.pollTask, "the poll is cleared with its last check")
        await coordinator.refresh()
        XCTAssertEqual(fetches.value, 2, "the refresh polled again")
        await first.value
    }

    func testLocalEraseStopsTheServicesAndDropsWhatTheyHeld() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let mac = try XCTUnwrap(harness.macDeviceID)
        harness.library.vault.setDeviceServicesStopHandler {
            MainActor.assumeIsolated { coordinator.stopForLocalErase() }
        }
        _ = try await harness.startAndScan()

        try await harness.library.vault.eraseLocalLibrary(confirmation: LocalVaultEraseLanguage.english.confirmationText,
                                                    language: .english, using: .allow)

        XCTAssertFalse(coordinator.hasIdentity)
        XCTAssertNil(coordinator.services)
        XCTAssertNil(coordinator.pairing)
        XCTAssertTrue(coordinator.devices.isEmpty)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty)
        XCTAssertEqual(harness.script.pushUnregistrations, 1, "the erase unregisters from pushes")
        let backend = harness.backend
        try await harness.waitUntil { !backend.removedInboxes.isEmpty }
        XCTAssertEqual(harness.backend.removedInboxes, [mac], "the inbox is deleted on a best-effort basis")
    }

    /// After a local erase stopped the services, the next identity this
    /// process opens registers for pushes again.
    func testServicesOpenedAfterALocalEraseRegisterForPushesAgain() async throws {
        try await harness.pairPhone()
        XCTAssertEqual(harness.script.pushRegistrations, 1)
        harness.coordinator.stopForLocalErase()
        XCTAssertEqual(harness.script.pushUnregistrations, 1)
        // The keys were not erased here, so the identity opens again.
        await harness.coordinator.devicesOpened()
        XCTAssertTrue(harness.coordinator.hasIdentity)
        XCTAssertEqual(harness.script.pushRegistrations, 2)
    }
}


/// Holds account checks until the test releases them.
private final class AccountGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if released { return true }
                waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let continuations = lock.withLock {
            released = true
            defer { waiting = [] }
            return waiting
        }
        continuations.forEach { $0.resume() }
    }
}

/// Counts inbox fetches made on any executor.
private final class FetchCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Holds a send until the test opens it.
private final class StallGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                if opened { return true }
                waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            defer { waiting = [] }
            return waiting
        }
        resumed.forEach { $0.resume() }
    }
}
