import AppKit
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import CoreImage
import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Settings → Devices as the person drives it (#288): the model over the
/// real coordinator, with software keys, the in-memory transport and a
/// simulated iPhone.
@MainActor
final class DevicesSettingsModelTests: AskKeyAppTestCase {
    private var harness: DeviceCoordinatorHarness!
    private var model: DevicesSettingsModel!
    private let previousLanguage = AppLanguage.current

    override func setUp() async throws {
        AppLanguage.current = "en"
        harness = try DeviceCoordinatorHarness()
        await harness.coordinator.launch()
        model = DevicesSettingsModel(coordinator: harness.coordinator)
    }

    override func tearDown() async throws {
        model = nil
        try harness?.close()
        harness = nil
        AppLanguage.current = previousLanguage
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, "no test leaves idle expiry held")
    }

    func testTheSectionIsAbsentWithoutCloudKitAndWithoutDeviceServices() throws {
        let library = try AgentAccessPolicyTestLibrary()
        defer { try? library.close() }
        let coordinator = DeviceCoordinator(environment: DeviceCoordinatorEnvironment(
            vault: library.vault, backend: nil, inboxState: VaultDeviceInboxStateStore(vault: library.vault),
            authenticate: { _, _ in .authenticated(.allow) }, isManagementSessionActive: { true },
            automaticPolling: false
        ))
        XCTAssertFalse(DevicesSettingsModel(coordinator: coordinator).isSectionVisible)
        // This process has no CloudKit entitlement, so whatever it installed is not configured.
        XCTAssertFalse(VaultViewModel.devicesSettingsModel?.isSectionVisible ?? false)
        XCTAssertTrue(model.isSectionVisible, "a configured build shows the section")
    }

    func testPairingNeedsTheManagementSession() async throws {
        harness.script.managementActive = false
        await model.pairDevice()
        let sheet = try XCTUnwrap(model.sheet)
        XCTAssertEqual(sheet.stage, .failed)
        XCTAssertEqual(sheet.message, "Unlock credential management to pair a device.")
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty, "nothing is created without the management session")
        await model.closeSheet()
        XCTAssertFalse(model.isSheetPresented)
    }

    /// #304: the QR code is a pairing link for the iPhone Camera, and the
    /// sheet says so in one line instead of showing the install link; the
    /// one-line approval statement stays, the warning box is gone.
    func testTheQRCodeIsAPairingLinkWithTheCameraInstruction() async throws {
        await model.pairDevice()
        let sheet = try XCTUnwrap(model.sheet)
        guard case .qrCode(let text, _) = sheet.stage else { return XCTFail("the QR code") }
        XCTAssertTrue(text.hasPrefix("https://askkey.sudohg.com/pair#"))
        XCTAssertEqual(text.count, 171)
        XCTAssertEqual(sheet.title, "Scan with Your iPhone")
        XCTAssertEqual(sheet.message, "Scan with the iPhone Camera. If Ask Key isn't installed, scanning leads you to install it.")
        XCTAssertTrue(sheet.showsApprovalStatement)
        XCTAssertEqual(PairingSheetPresentation.approvalStatement, "Once paired, this iPhone can approve agent requests.")
        XCTAssertFalse(sheet.message?.contains("askkey.sudohg.com") ?? true)
        await model.closeSheet()
    }

    /// #304: a QR code that expired before a request was frozen offers
    /// **New QR Code**, which starts a new session in place with a new
    /// session ID and secret, also once the old session reached its own
    /// expiry; it keeps the management-session rule.
    func testAnExpiredQRCodeOffersANewQRCodeWithANewSession() async throws {
        await model.pairDevice()
        guard case .qrCode(let first, let expiresAt) = try XCTUnwrap(model.sheet).stage else { return XCTFail("a QR code") }
        let firstPayload = try PairingQRPayload(text: first)

        // The QR code expired; the session is still open.
        harness.clock.advance(by: expiresAt.timeIntervalSince(harness.clock.now()) + 1)
        await harness.coordinator.refresh()
        guard case .qrCode(first, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("the expired QR code") }
        await model.pairAgain()
        guard case .qrCode(let second, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("a new QR code") }
        let secondPayload = try PairingQRPayload(text: second)
        XCTAssertNotEqual(secondPayload.sessionID, firstPayload.sessionID)
        XCTAssertNotEqual(secondPayload.bytes[17..<49], firstPayload.bytes[17..<49], "a new pairing secret")
        XCTAssertTrue(model.isSheetPresented)

        // The session reached its own expiry with nothing frozen.
        harness.clock.advance(by: 11 * 60)
        await harness.coordinator.refresh()
        let expired = try XCTUnwrap(model.sheet)
        XCTAssertEqual(expired.stage, .qrCodeExpired)
        XCTAssertEqual(expired.title, "Scan with Your iPhone")
        XCTAssertTrue(expired.showsApprovalStatement)
        XCTAssertEqual(PairingSheetPresentation.expiredQRCode, "QR code expired.")
        // The expired frame draws a pattern blurred in the bitmap itself: no
        // QR reader finds a code in it, while it finds one unblurred.
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        func codes(in image: NSImage?) throws -> Int {
            let cgImage = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            return detector.features(in: CIImage(cgImage: cgImage)).count
        }
        XCTAssertEqual(try codes(in: DevicesSettingsModel.makeQRImage(String(repeating: "x", count: 171))), 1)
        XCTAssertEqual(try codes(in: DevicesSettingsModel.expiredQRImage), 0)
        await model.pairAgain()
        guard case .qrCode(let third, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("a new QR code") }
        XCTAssertNotEqual(try PairingQRPayload(text: third).sessionID, secondPayload.sessionID)

        // New QR Code needs the management session, like Pair a Device….
        harness.clock.advance(by: 11 * 60)
        await harness.coordinator.refresh()
        XCTAssertEqual(model.sheet?.stage, .qrCodeExpired)
        harness.script.managementActive = false
        await model.pairAgain()
        XCTAssertEqual(model.sheet?.stage, .failed)
        XCTAssertEqual(model.sheet?.message, "Unlock credential management to pair a device.")
        XCTAssertTrue(harness.coordinator.devices.isEmpty)
        await model.closeSheet()
        XCTAssertFalse(model.isSheetPresented)
    }

    func testTheCodeFieldAppearsOnlyAfterTheVerifiedReveal() async throws {
        await model.pairDevice()
        guard case .qrCode(let text, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("the QR code") }
        XCTAssertNotNil(DevicesSettingsModel.makeQRImage(text), "Core Image draws the QR code")
        XCTAssertFalse(try XCTUnwrap(model.sheet).shownText.contains { $0.contains(text) }, "the payload is drawn, never written")

        try await harness.phone.scan(text)
        await harness.coordinator.refresh()
        let waiting = try XCTUnwrap(model.sheet)
        XCTAssertEqual(waiting.stage, .waitingForIPhone, "no field before the reveal")
        XCTAssertEqual(waiting.peer?.displayName, "Synthetic Phone")
        XCTAssertTrue(waiting.shownText.contains("iPhone (not verified)"), "the platform is never shown as verified")
        XCTAssertEqual(waiting.message, "If the iPhone has shown a code for over 10 seconds, cancel and pair again.")
        model.codeEntry = "123456"
        XCTAssertFalse(model.canConfirm)
        await model.confirm()
        XCTAssertEqual(model.sheet?.stage, .waitingForIPhone, "an entry before the reveal is not taken")

        try await harness.phone.poll()
        await harness.coordinator.refresh()
        XCTAssertEqual(model.sheet?.stage, .codeEntry(accepted: false))
        XCTAssertEqual(model.sheet?.message, "Enter only the code shown in Ask Key on the iPhone.")
        await model.closeSheet()
    }

    func testAWrongCodeAsksForNoAuthenticationAndCountsOneAttempt() async throws {
        let code = try await reachCodeEntry()
        model.codeEntry = "12 34"
        await model.confirm()
        XCTAssertEqual(model.sheet?.feedback, "Enter the six half-width digits shown on the iPhone.")
        XCTAssertEqual(model.codeEntry, "12 34", "a malformed entry stays for correcting and is not counted")
        guard case .enteringCode(_, 3) = harness.coordinator.pairing else { return XCTFail("still three attempts") }

        model.codeEntry = Self.wrong(code)
        await model.confirm()
        XCTAssertEqual(model.sheet?.feedback, "That code doesn't match. 2 attempts left.")
        XCTAssertEqual(model.sheet?.feedbackIsWarning, true)
        XCTAssertEqual(model.codeEntry, "")
        guard case .enteringCode(_, 2) = harness.coordinator.pairing else { return XCTFail("one attempt counted") }
        model.codeEntry = Self.wrong(code)
        await model.confirm()
        XCTAssertEqual(model.sheet?.feedback, "That code doesn't match. 1 attempt left.")
        XCTAssertTrue(harness.script.authenticationReasons.isEmpty, "a wrong code asks for no authentication")
        XCTAssertTrue(harness.macConfirmations().isEmpty)
        await model.closeSheet()
    }

    func testAMatchingCodeNeedsAuthenticationACancelStoresNothingAndARetryNeedsNoNewEntry() async throws {
        let code = try await reachCodeEntry()
        harness.script.authenticationResults = [.cancelled, .failed]
        model.codeEntry = code

        await model.confirm()
        XCTAssertEqual(harness.script.authenticationReasons, [ManagementAuthenticationAction.pairDevice.reasonKey],
                       "the matching code asks for system authentication with the pairing reason at once")
        XCTAssertEqual(model.sheet?.stage, .codeEntry(accepted: true))
        XCTAssertEqual(model.sheet?.title, "Confirm Pairing")
        XCTAssertEqual(model.sheet?.message, "Once confirmed, “Synthetic Phone” can approve this Mac's agent requests.",
                       "it says the iPhone will approve before system authentication")
        XCTAssertEqual(model.sheet?.feedback, "System authentication was cancelled; you can confirm again.")
        XCTAssertEqual(model.codeEntry, "", "the accepted entry is not shown again")
        XCTAssertTrue(model.canConfirm, "confirming again needs no new entry")
        XCTAssertTrue(harness.macConfirmations().isEmpty)
        XCTAssertTrue(harness.coordinator.devices.isEmpty)
        let remainingPeers = try await harness.library.vault.pairedDeviceRegistry().list().devices
        XCTAssertTrue(remainingPeers.isEmpty)

        await model.confirm()
        XCTAssertEqual(model.sheet?.feedback, "System authentication didn't succeed; you can confirm again.")
        XCTAssertTrue(harness.macConfirmations().isEmpty)

        await model.confirm()
        XCTAssertEqual(harness.script.authenticationReasons.count, 3)
        XCTAssertEqual(model.sheet?.stage, .waitingForIPhoneConfirmation)
        XCTAssertEqual(harness.macConfirmations().count, 1)
        try await harness.phone.confirm()
        try await harness.phone.poll()
        await harness.coordinator.refresh()
        XCTAssertEqual(model.sheet?.stage, .paired)
        XCTAssertEqual(harness.coordinator.devices.count, 1)
        await model.closeSheet()
        XCTAssertEqual(harness.coordinator.devices.count, 1, "Done keeps the device")
        XCTAssertTrue(harness.macSent(.pairingCancellation).isEmpty)
    }

    func testLockAndStartingAnotherPairingPreserveTheCommittedPin() async throws {
        try await harness.pairPhoneLeavingSheetOpen()
        let pin = try XCTUnwrap(harness.coordinator.devices.first?.pairingID)
        await harness.coordinator.managementSessionEnded()
        XCTAssertNil(model.sheet)
        XCTAssertEqual(harness.coordinator.devices.first?.pairingID, pin)
        try await harness.pairPhoneLeavingSheetOpen()
        let replacement = try XCTUnwrap(harness.coordinator.devices.first?.pairingID)
        XCTAssertNotEqual(replacement, pin)
        await model.pairAgain()
        guard case .qrCode = model.sheet?.stage else { return XCTFail("expected a fresh QR code") }
        XCTAssertEqual(harness.coordinator.devices.first?.pairingID, replacement)
        XCTAssertTrue(harness.macSent(.pairingCancellation).isEmpty)
    }

    func testThreeWrongCodesExpiryAndASecondResponderStoreNothing() async throws {
        let code = try await reachCodeEntry()
        for _ in 0..<3 {
            model.codeEntry = Self.wrong(code)
            await model.confirm()
        }
        XCTAssertEqual(model.sheet?.stage, .ended(canPairAgain: true))
        XCTAssertEqual(model.sheet?.message, "The code didn't match three times, so pairing ended.")

        await model.pairAgain()
        guard case .qrCode(let text, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("a new QR code") }
        XCTAssertTrue(model.isSheetPresented)
        harness.clock.advance(by: 11 * 60)
        await harness.coordinator.refresh()
        // Nothing was frozen: still the expired QR code with New QR Code (#304).
        XCTAssertEqual(model.sheet?.stage, .qrCodeExpired)
        XCTAssertEqual(model.sheet?.message, PairingSheetPresentation.cameraInstruction)

        await model.pairAgain()
        guard case .qrCode(let second, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("a new QR code") }
        XCTAssertNotEqual(second, text)
        let other = try SimulatedPairingPhone(transport: harness.transport, clock: harness.clock)
        try await harness.phone.scan(second)
        try await other.scan(second, name: "Synthetic Other Phone")
        await harness.coordinator.refresh()
        XCTAssertEqual(model.sheet?.message, "Another device also scanned this QR code, so pairing ended.")

        XCTAssertTrue(harness.coordinator.devices.isEmpty)
        let remainingPeers = try await harness.library.vault.pairedDeviceRegistry().list().devices
        XCTAssertTrue(remainingPeers.isEmpty)
        XCTAssertTrue(harness.script.authenticationReasons.isEmpty)
        await model.closeSheet()
    }

    func testTheSheetNeverShowsTheMacsCode() async throws {
        var shown: [String] = []
        func record() { shown += model.sheet?.shownText ?? []; shown.append(model.codeEntry) }
        await model.pairDevice()
        record()
        guard case .qrCode(let text, _) = try XCTUnwrap(model.sheet).stage else { return XCTFail("the QR code") }
        try await harness.phone.scan(text)
        await harness.coordinator.refresh()
        record()
        try await harness.phone.poll()
        await harness.coordinator.refresh()
        record()
        let shownCode = await harness.phone.shownCode()
        let code = try XCTUnwrap(shownCode)
        model.codeEntry = Self.wrong(code)
        await model.confirm()
        record()
        harness.script.authenticationResults = [.cancelled]
        model.codeEntry = code
        await model.confirm()
        record()
        await model.confirm()
        record()
        try await harness.phone.confirm()
        try await harness.phone.poll()
        await harness.coordinator.refresh()
        record()

        let digits = code.replacingOccurrences(of: " ", with: "")
        for text in shown {
            XCTAssertFalse(text.contains(digits) || text.contains(code), "the sheet shows the code: \(text)")
        }
        await model.closeSheet()
    }

    func testRemoveAsksForConfirmationFirst() async throws {
        try await harness.pairPhone()
        let row = try XCTUnwrap(harness.coordinator.devices.first)
        model.requestRemoval(row)
        XCTAssertEqual(model.removalCandidate, row.id)
        XCTAssertEqual(harness.coordinator.devices.count, 1, "asking removes nothing")
        XCTAssertEqual(DevicesPresentation.removalWarning(row),
                       "“Synthetic Phone” stops approving agent requests at once, and the requests sent to it close. Ask Key tries to tell the iPhone so it can remove this Mac. If it still lists this Mac, remove this Mac on that iPhone too.")
        XCTAssertEqual(DevicesPresentation.rowApproval(row)?.text, "Can approve agent requests.")
        model.cancelRemoval()
        await model.confirmRemoval()
        XCTAssertEqual(harness.coordinator.devices.count, 1, "a cancelled confirmation removes nothing")

        model.requestRemoval(row)
        await model.confirmRemoval()
        XCTAssertTrue(harness.coordinator.devices.isEmpty)
        XCTAssertNil(model.removalCandidate)
        XCTAssertEqual(harness.macSent(.unpairNotice).count, 1)
    }

    func testTheSectionReceivesOneModelThatClosesLeftoversOnEachVisit() async throws {
        // Settings is rebuilt on every visit; the section only receives the model.
        if let shared = VaultViewModel.devicesSettingsModel {
            XCTAssertTrue(VaultViewModel.devicesSettingsModel === shared, "one model for the App's coordinator")
        }
        try await harness.pairPhone()
        let row = try XCTUnwrap(harness.coordinator.devices.first)
        model.beginRename(row)
        model.requestRemoval(row)
        await model.sectionOpened()
        XCTAssertNil(model.renaming)
        XCTAssertNil(model.removalCandidate)
        XCTAssertEqual(harness.coordinator.devices.count, 1, "reopening the section removes nothing")
    }

    func testRemovingTheLastDeviceAfterAnAccountChangeLetsPairingStart() async throws {
        try await harness.pairPhone()
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-2")
        await harness.coordinator.devicesOpened()
        XCTAssertEqual(harness.coordinator.account, .accountChanged)
        XCTAssertFalse(model.canPair, "pairing waits until the other account's devices are removed")

        model.requestRemoval(try XCTUnwrap(harness.coordinator.devices.first))
        await model.confirmRemoval()
        XCTAssertTrue(harness.coordinator.devices.isEmpty)
        XCTAssertEqual(harness.coordinator.account, .available, "the new account becomes the empty list's")
        XCTAssertTrue(model.canPair)
    }

    func testRenameTestDeliveryAndRowText() async throws {
        try await harness.pairPhone()
        let row = try XCTUnwrap(harness.coordinator.devices.first)
        XCTAssertTrue(DevicesPresentation.rowSummary(row).hasPrefix("iPhone · Paired "))
        XCTAssertTrue(DevicesPresentation.rowReachability(row).text.hasPrefix("Last reached "))
        XCTAssertEqual(DevicesPresentation.rowDeliveryCheck(row), .init(text: "Delivery check answered", isWarning: false))

        model.beginRename(row)
        model.renameDraft = " \u{202E} "
        XCTAssertFalse(model.canSaveRename, "a name that cleans to nothing can't be saved")
        model.renameDraft = "Work iPhone"
        await model.saveRename()
        XCTAssertNil(model.renaming)
        XCTAssertEqual(harness.coordinator.devices.first?.displayName, "Work iPhone")

        let checks = harness.macSent(.deliveryCheck).count
        await model.testDelivery(try XCTUnwrap(harness.coordinator.devices.first))
        XCTAssertEqual(harness.macSent(.deliveryCheck).count, checks + 1)
        XCTAssertEqual(DevicesPresentation.rowDeliveryCheck(try XCTUnwrap(harness.coordinator.devices.first)),
                       .init(text: "Delivery check sent", isWarning: false))

        harness.backend.accountState = .noAccount
        await harness.coordinator.devicesOpened()
        XCTAssertFalse(model.canTestDelivery, "no delivery check without the account")
        let unreachable = try XCTUnwrap(harness.coordinator.devices.first)
        XCTAssertEqual(DevicesPresentation.rowReachability(unreachable), .init(text: "Can't be reached", isWarning: true))
        XCTAssertNil(DevicesPresentation.rowDeliveryCheck(unreachable), "an older check result would contradict it")

        harness.script.managementActive = false
        model.beginRename(try XCTUnwrap(harness.coordinator.devices.first))
        model.renameDraft = "Locked Rename"
        await model.saveRename()
        XCTAssertEqual(harness.coordinator.lastIssue, .managementRequired)
        XCTAssertEqual(DevicesPresentation.issueMessage(.managementRequired),
                       "Credential management is locked. Unlock it, then try again.")
        XCTAssertEqual(harness.coordinator.devices.first?.displayName, "Work iPhone")
    }

    func testAnUnusableIdentityOffersAResetThatAsksFirst() async throws {
        try await harness.pairPhone()
        harness.backend.restoreFails = true
        await harness.relaunch()
        model = DevicesSettingsModel(coordinator: harness.coordinator)
        XCTAssertEqual(harness.coordinator.availability, .identityUnusable)
        XCTAssertTrue(model.offersReset)
        XCTAssertFalse(model.canPair)
        XCTAssertEqual(model.notice, .init(text: "This Mac's device keys no longer work, for example after Migration Assistant or a restore. Reset the device identity, then pair your devices again.", isWarning: true))

        model.requestReset()
        XCTAssertTrue(model.confirmingReset)
        XCTAssertFalse(harness.library.keys.deviceItems.isEmpty, "asking deletes nothing")
        model.cancelReset()
        await model.confirmReset()
        XCTAssertEqual(harness.coordinator.availability, .identityUnusable, "a cancelled confirmation deletes nothing")

        model.requestReset()
        await model.confirmReset()
        XCTAssertEqual(harness.coordinator.availability, .ready)
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty, "the reset deletes the keys and the list")
        XCTAssertFalse(model.offersReset)
        XCTAssertTrue(model.canPair)
    }

    func testEachUnavailableStateShowsItsMessage() async throws {
        harness.backend.accountState = .noAccount
        await model.pairDevice()
        XCTAssertEqual(model.sheet?.stage, .failed)
        let signedOut = "iCloud is signed out, so paired devices can't be reached. To pair, sign in with the same Apple Account as your iPhone."
        XCTAssertEqual(model.sheet?.message, signedOut)
        XCTAssertEqual(model.notice, .init(text: signedOut, isWarning: true))
        await model.closeSheet()
        XCTAssertTrue(harness.library.keys.deviceItems.isEmpty, "no key is stored without an account")

        harness.backend.isSecureEnclaveAvailable = false
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-1")
        XCTAssertEqual(model.notice.text, "This Mac has no Secure Enclave, so it can't keep device keys safe and can't pair.",
                       "said before any attempt")
        XCTAssertFalse(model.canPair)
        await harness.coordinator.startPairing()
        XCTAssertEqual(model.sheet?.message, "This Mac has no Secure Enclave, so it can't keep device keys safe and can't pair.")
        await model.closeSheet()
        XCTAssertFalse(model.canPair)

        func notice(_ availability: DeviceServicesAvailability, _ account: DeviceAccountStatus = .available,
                    count: Int = 1, storage: String? = nil) -> DevicesPresentation.Notice {
            DevicesPresentation.sectionNotice(availability: availability, account: account, deviceCount: count,
                                              storageFailureMessage: storage)
        }
        let states: [(DevicesPresentation.Notice, String)] = [
            (notice(.secureEnclaveUnavailable), "This Mac has no Secure Enclave, so it can't keep device keys safe and can't pair."),
            (notice(.ready, .noAccount), signedOut),
            (notice(.ready, .restricted), "iCloud is restricted on this Mac, for example by Screen Time or a device management profile, so devices can't be reached."),
            (notice(.ready, .temporarilyUnavailable), "Ask Key can't reach iCloud right now, so devices can't be reached. Check the connection."),
            (notice(.ready, .accountChanged), "This Mac now uses a different Apple Account than the one these devices were paired in, so they can't be reached. Sign back in, or remove them and pair again."),
            (notice(.identityUnusable), "This Mac's device keys no longer work, for example after Migration Assistant or a restore. Reset the device identity, then pair your devices again."),
            (notice(.listRefused), "The list of paired devices failed its integrity check, so Ask Key won't use it. Reset the device identity, then pair your devices again."),
            (notice(.storageUnavailable, storage: "Synthetic keychain message."), "Synthetic keychain message."),
            (notice(.ready, count: PairedDeviceList.maximumCount), "8 devices are paired, the most Ask Key allows. Remove one to pair another."),
        ]
        for (notice, text) in states {
            XCTAssertEqual(notice, .init(text: text, isWarning: true))
        }
        XCTAssertFalse(notice(.ready).isWarning)
        XCTAssertFalse(DevicesPresentation.canPair(availability: .ready, account: .available,
                                                   deviceCount: PairedDeviceList.maximumCount, isPairing: false))
        XCTAssertFalse(DevicesPresentation.canPair(availability: .ready, account: .accountChanged, deviceCount: 1, isPairing: false))
        XCTAssertTrue(DevicesPresentation.canPair(availability: .ready, account: .noAccount, deviceCount: 0, isPairing: false),
                      "signing in again can be retried from Pair a Device…")
    }

    func testEveryEndAndStartFailureHasItsOwnMessage() {
        let reasons: [PairingEndReason] = [.cancelled, .codeMismatch, .commitmentMismatch, .cancelledByPeer, .undoneByPeer,
                                           .secondRequest, .expired, .deviceLimitReached, .keyConflict, .peerRemoved,
                                           .identityUnusable]
        XCTAssertEqual(Set(reasons.map(PairingSheetPresentation.endMessage)).count, reasons.count)
        let failures: [PairingStartFailure] = [.managementRequired, .secureEnclaveUnavailable, .accountUnavailable(.noAccount),
                                               .accountUnavailable(.restricted), .iCloudUnavailable, .identityUnusable,
                                               .storageUnavailable, .keyCreationFailed]
        XCTAssertEqual(Set(failures.map(PairingSheetPresentation.startFailureMessage)).count, failures.count)
    }

    // MARK: Support

    private func reachCodeEntry() async throws -> String {
        await model.pairDevice()
        guard case .qrCode(let text, _) = try XCTUnwrap(model.sheet).stage else {
            XCTFail("the QR code")
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        try await harness.phone.scan(text)
        await harness.coordinator.refresh()
        try await harness.phone.poll()
        await harness.coordinator.refresh()
        XCTAssertEqual(model.sheet?.stage, .codeEntry(accepted: false))
        let shownCode = await harness.phone.shownCode()
        return try XCTUnwrap(shownCode)
    }

    private static func wrong(_ code: String) -> String {
        let digits = code.replacingOccurrences(of: " ", with: "")
        return String(format: "%06d", (Int(digits)! + 1) % 1_000_000)
    }
}

extension PairingSheetPresentation {
    /// Every piece of text the sheet shows, for the check that none carries a code.
    var shownText: [String] {
        var texts = [title, message, feedback].compactMap { $0 }
        if let peer { texts += [peer.displayName, Self.peerPlatform(peer)] }
        return texts
    }
}
