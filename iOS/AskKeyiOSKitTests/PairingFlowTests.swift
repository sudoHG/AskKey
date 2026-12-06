import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

@MainActor
final class PairingFlowTests: XCTestCase {
    private var world: TestWorld!

    override func setUp() async throws {
        world = TestWorld()
        await world.setUpPhone()
    }

    override func tearDown() async throws {
        world = nil
    }

    func testSameAccountNotificationEndsTheJoinedSession() async throws {
        let flow = try await world.scanMacCode()
        XCTAssertEqual(flow.stage, .waitingForCode)
        let old = try world.model.deviceAccess.permit()
        world.factory.signalAccountChange()
        XCTAssertFalse(old.isValid)
        for _ in 0..<200 where flow.stage != .failed(.ended) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(flow.stage, .failed(.ended))
        await world.model.refreshAccount()
        XCTAssertTrue(try world.model.deviceAccess.permit().isValid)
        XCTAssertFalse(old.isValid)
    }

    func testNotificationDuringAccountRecheckDiscardsTheEarlierAnswer() async throws {
        let phone = try world.phone.deviceID
        let cloud = world.cloud
        let first = expectation(description: "first account check")
        let second = expectation(description: "notification started another check")
        let (waitingFirst, resumeFirst) = AsyncStream<Void>.makeStream()
        let (waitingSecond, resumeSecond) = AsyncStream<Void>.makeStream()
        defer { resumeFirst.finish(); resumeSecond.finish(); cloud.callHook = nil }
        cloud.clearCalls()
        cloud.callHook = { call in
            guard call.kind == .accountState else { return }
            if cloud.calls(by: phone).filter({ $0 == .accountState }).count == 1 {
                first.fulfill()
                for await _ in waitingFirst {}
            } else {
                second.fulfill()
                for await _ in waitingSecond {}
            }
        }
        let earlier = Task { await world.model.refreshAccount() }
        await fulfillment(of: [first], timeout: 2)
        let permit = try world.model.deviceAccess.permit()
        world.factory.signalAccountChange()
        XCTAssertFalse(permit.isValid)
        await fulfillment(of: [second], timeout: 2)
        resumeFirst.finish()
        await earlier.value
        XCTAssertThrowsError(try world.model.deviceAccess.permit())
        XCTAssertFalse(cloud.calls(by: phone).contains(.prepareInbox))
        resumeSecond.finish()
        for _ in 0..<200 where !cloud.calls(by: phone).contains(.prepareInbox) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(try world.model.deviceAccess.permit().isValid)
        XCTAssertFalse(permit.isValid)
    }

    // MARK: Scanner

    func testUndoStorageFailureDuringAccountCheckShowsUnavailableUntilRecovery() async throws {
        let model = world.model
        let services = try XCTUnwrap(model.services)
        model.deviceAccess.invalidateStorage()
        world.keychain.unreadableAccounts = [DeviceKeychainAccount.pairingUndos]
        let failed = await model.checkAccount(services)
        XCTAssertNil(failed)
        XCTAssertThrowsError(try model.deviceAccess.token())
        XCTAssertFalse(model.accountChecked)
        XCTAssertEqual(model.accountNotice, .unavailable)

        world.keychain.unreadableAccounts = []
        let flow = try await world.scanMacCode()
        XCTAssertTrue(model.accountChecked)
        XCTAssertNil(model.accountNotice)
        XCTAssertEqual(flow.stage, .waitingForCode)
    }

    func testOlderUndoRecoveryCannotOverwriteANewerAccountNotice() async throws {
        try await world.pair()
        let model = world.model, services = try XCTUnwrap(model.services)
        let cases: [(CloudKitAccountState, AccountNotice)] = [
            (.noAccount, .signedOut), (.restricted, .restricted), (.accountChanged(userRecordName: "_user-b"), .previousAccount),
        ]
        for (state, notice) in cases {
            model.deviceAccess.invalidateAccount()
            world.cloud.accountState = .available(userRecordName: "_user-a")
            let held = expectation(description: "registry held before undo recovery")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let holding = Task { await services.registry.holdForAccountCheck(held, release: release) }
            await fulfillment(of: [held], timeout: 2)
            let earlier = Task { await model.checkAccount(services) }
            let deadline = ContinuousClock.now + .seconds(2)
            while (try? model.deviceAccess.token()) == nil {
                guard .now < deadline else { return XCTFail("the earlier check never opened traffic") }
                await Task.yield()
            }

            world.cloud.accountState = state
            let newer = await model.checkAccount(services)
            XCTAssertNil(newer)
            XCTAssertEqual(model.accountNotice, notice)
            release.signal()
            await holding.value
            let stale = await earlier.value
            XCTAssertNil(stale)
            XCTAssertTrue(model.accountChecked)
            XCTAssertEqual(model.accountNotice, notice)
            XCTAssertThrowsError(try model.deviceAccess.token())
        }
    }

    func testScannerRefusesInvalidForeignAndExpiredCodesWithTheirOwnMessages() async throws {
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        XCTAssertEqual(flow.camera, .unavailable)

        await flow.handleScanned("https://example.com/not-a-pairing-code")
        XCTAssertEqual(flow.scanProblem, .notAPairingCode)
        XCTAssertEqual(flow.stage, .scanning)

        await flow.handleScanned(PairingQRPayload.prefix + "damaged")
        XCTAssertEqual(flow.scanProblem, .invalid)

        let qr = try await world.mac.startPairing(displayName: TestWorld.macName)
        world.clock.advance(by: 5 * 60 + 1)
        await flow.handleScanned(qr.text)
        XCTAssertEqual(flow.scanProblem, .expired)
        XCTAssertEqual(flow.stage, .scanning)
        XCTAssertTrue(world.cloud.sent(.pairingRequest, from: try world.phone.deviceID).isEmpty)
    }

    func testARefusedCodeThatStaysInViewIsNotHandledAgainUntilDismissed() async throws {
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        await flow.handleScanned("not a pairing code")
        flow.scanProblem = nil
        await flow.handleScanned("not a pairing code")
        XCTAssertNil(flow.scanProblem)
        flow.dismissScanProblem()
        await flow.handleScanned("not a pairing code")
        XCTAssertEqual(flow.scanProblem, .notAPairingCode)
    }

    func testSupersededScanCannotFetchCardBeforeTheInboxChecksTheAccount() async throws {
        let phone = try world.phone.deviceID
        let qr = try await world.mac.startPairing(displayName: TestWorld.macName)
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        world.model.accountChecked = false
        let (scanGate, releaseScan) = AsyncStream<Void>.makeStream()
        let (pollGate, releasePoll) = AsyncStream<Void>.makeStream()
        defer { releaseScan.finish(); releasePoll.finish() }
        let scanChecking = expectation(description: "scan checking account")
        let pollChecking = expectation(description: "inbox checking account")
        let cloud = world.cloud
        cloud.clearCalls()
        cloud.callHook = { call in
            guard call.kind == .accountState else { return }
            if cloud.calls(by: phone).filter({ $0 == .accountState }).count == 1 {
                scanChecking.fulfill()
                for await _ in scanGate {}
            } else {
                pollChecking.fulfill()
                for await _ in pollGate {}
            }
        }
        let scan = Task { await flow.handleScanned(qr.text) }
        await fulfillment(of: [scanChecking], timeout: 2)
        let poll = Task { await world.model.processInbox() }
        await fulfillment(of: [pollChecking], timeout: 2)
        releaseScan.finish()
        await scan.value
        XCTAssertEqual(flow.stage, .scanning)
        XCTAssertEqual(cloud.calls(by: phone), [.accountState, .accountState])
        releasePoll.finish()
        _ = await poll.value
        cloud.callHook = nil
        flow.dismissScanProblem()
        await flow.handleScanned(qr.text)
        XCTAssertEqual(flow.stage, .waitingForCode)
        XCTAssertEqual(cloud.sent(.pairingRequest, from: phone).count, 1)
    }

    func testCameraIsRequestedOnceWhenNotDetermined() async throws {
        world.camera.current = .notDetermined
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        await flow.prepareCamera()
        XCTAssertEqual(flow.camera, .authorized)
    }

    // MARK: Code

    func testNoCodeBeforeTheChallenge() async throws {
        let flow = try await world.scanMacCode()
        XCTAssertEqual(flow.stage, .waitingForCode)
        XCTAssertEqual(world.cloud.sent(.pairingRequest, from: try world.phone.deviceID).count, 1)
        await flow.refresh()
        XCTAssertEqual(flow.stage, .waitingForCode, "the Mac has not answered")
    }

    func testNoCodeUntilTheRevealIsSavedAndTheRetryKeepsItsMessageID() async throws {
        let phoneID = try world.phone.deviceID
        world.cloud.failSends { $0.kind == Int64(MessageKind.pairingReveal.rawValue) }
        let flow = try await world.scanMacCode()
        _ = try await world.mac.poll()
        await flow.refresh()
        XCTAssertEqual(flow.stage, .waitingForCode, "a verified challenge alone shows no code")
        world.cloud.failSends(where: nil)
        await flow.refresh()
        guard case .code(let display) = flow.stage else { return XCTFail("expected the code, got \(flow.stage)") }
        XCTAssertEqual(display.macName, TestWorld.macName)
        XCTAssertFalse(display.confirmed)
        XCTAssertEqual(display.digits.count, 7)
        let reveals = world.cloud.sent(.pairingReveal, from: phoneID)
        XCTAssertGreaterThanOrEqual(reveals.count, 2)
        XCTAssertEqual(Set(reveals.map(\.recordName)).count, 1, "a failed save is retried with the same message ID")
    }

    func testTheCodeMatchesWhatTheMacExpects() async throws {
        let (_, display) = try await world.reachCode()
        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        guard case .codeAccepted? = await world.mac.pairingPhase else { return XCTFail("the Mac refused the code") }
    }

    func testConfirmSignsWithTheApprovalKeyAndSuccessWaitsForTheMac() async throws {
        let phone = try world.phone
        let (flow, display) = try await world.reachCode()
        await flow.confirm()
        XCTAssertEqual(phone.approvalReasons.count, 1)
        XCTAssertTrue(phone.approvalReasons[0].contains(TestWorld.macName))
        XCTAssertEqual(world.cloud.sent(.pairingConfirmation, from: phone.deviceID).count, 1)
        XCTAssertEqual(flow.stage, .code(PairingCodeDisplay(digits: display.digits, macName: TestWorld.macName,
                                                            confirmed: true)))
        XCTAssertTrue(world.model.pairedMacs.isEmpty, "nothing is stored before the Mac's confirmation")

        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        try await world.mac.confirmPairing(approvalReason: "Pair")
        await flow.refresh()
        XCTAssertEqual(flow.stage, .paired(macName: TestWorld.macName))
        XCTAssertEqual(world.model.pairedMacs.map(\.name), [TestWorld.macName])
        XCTAssertNil(world.model.pairedMacs.first?.lastReachedAt, "not reached yet until a delivery check")
        _ = try await world.mac.poll()
        let macList = try await world.mac.pairedDevices()
        XCTAssertEqual(macList.map(\.deviceID), [phone.deviceID])
    }

    func testCommittedPhoneHonorsMacCancellationAfterOriginalAccountReturns() async throws {
        let (flow, display) = try await world.reachCode()
        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        try await world.mac.confirmPairing(approvalReason: "Pair")
        await flow.refresh()
        await flow.confirm()
        XCTAssertEqual(flow.stage, .paired(macName: TestWorld.macName))
        await world.model.closePairingAndWait()
        let services = try XCTUnwrap(world.model.services)
        let original = services.messenger
        await world.mac.cancelPairing()
        world.cloud.accountState = .available(userRecordName: "_user-b")
        await world.model.refreshAccount()
        XCTAssertFalse(services.messenger === original)
        let stored = try await services.registry.list()
        XCTAssertEqual(stored.devices.count, 1)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await world.model.processInbox()
        let undone = try await services.registry.list()
        XCTAssertTrue(undone.devices.isEmpty)
        XCTAssertTrue(world.cloud.sent(.pairingCancellation, from: try world.phone.deviceID).isEmpty)
    }

    func testCommittedPhoneRetriesCancellationAfterReadFailureAndFailedFirstUndoIntent() async throws {
        let (flow, display) = try await world.reachCode()
        _ = try await world.mac.poll()
        try await world.mac.enterPairingCode(display.digits)
        try await world.mac.confirmPairing(approvalReason: "Pair")
        await flow.confirm()
        await flow.refresh()
        XCTAssertEqual(flow.stage, .paired(macName: TestWorld.macName))
        let store = world.model.listStore
        let pin = try XCTUnwrap(store.loadPairedDeviceList().devices.first)
        world.keychain.unreadableAccounts = [DeviceKeychainAccount.pairedDevices]
        XCTAssertThrowsError(try store.loadPairedDeviceList())
        world.keychain.unreadableAccounts = []
        await world.model.refreshAccount()
        await world.mac.cancelPairing()
        world.keychain.rejectWrite = { account, _ in account == DeviceKeychainAccount.pairingUndos }
        await world.model.processInbox()
        XCTAssertThrowsError(try world.model.deviceAccess.token())
        XCTAssertNil(try world.keychain.data(for: DeviceKeychainAccount.pairingUndos))
        XCTAssertTrue(try store.revokedPairings().isEmpty)
        XCTAssertEqual(try store.loadPairedDeviceList().devices.first?.pairingID, pin.pairingID)
        world.keychain.rejectWrite = nil
        await world.model.processInbox()
        XCTAssertTrue(try store.loadPairedDeviceList().devices.isEmpty)
    }

    /// The Face ID that confirms pairing is the consent (#336): its reason
    /// names the Mac and approval, and the paired Mac's requests are accepted
    /// with no further step, on both sides.
    func testPairingMakesThisIPhoneAcceptTheMacsRequests() async throws {
        let phone = try world.phone
        try await world.pair()
        XCTAssertEqual(phone.approvalReasons.first, String(localized: "pairing.confirm.reason \(TestWorld.macName)", bundle: .kit))
        XCTAssertEqual(world.model.pairedMacs.first?.isApprover, true, "the iPhone's entry for the Mac carries the flag")
        let macEntry = try await world.phoneEntry()
        XCTAssertTrue(macEntry.isApprover, "the Mac's entry for the iPhone carries it too")
        try await world.sendRequest()
        await world.model.processInbox()
        XCTAssertEqual(world.model.requests.count, 1, "no approve step before the first request")
    }

    func testCancelledFaceIDSendsNothingAndCanBeRetried() async throws {
        let phone = try world.phone
        let (flow, _) = try await world.reachCode()
        phone.approvalBehavior = .cancel
        await flow.confirm()
        XCTAssertEqual(flow.confirmProblem, .cancelled)
        XCTAssertTrue(world.cloud.sent(.pairingConfirmation, from: phone.deviceID).isEmpty)
        guard case .code(let display) = flow.stage else { return XCTFail("the code must stay") }
        XCTAssertFalse(display.confirmed)

        phone.approvalBehavior = .fail
        await flow.confirm()
        XCTAssertEqual(flow.confirmProblem, .failed)
        XCTAssertTrue(world.cloud.sent(.pairingConfirmation, from: phone.deviceID).isEmpty)

        phone.approvalBehavior = .sign
        await flow.confirm()
        XCTAssertNil(flow.confirmProblem)
        XCTAssertEqual(phone.approvalReasons.count, 3, "every confirmation asks again")
        XCTAssertEqual(world.cloud.sent(.pairingConfirmation, from: phone.deviceID).count, 1)
    }

    func testCancelWithoutAChallengeSendsAWithdrawalAndStoresNothing() async throws {
        let phoneID = try world.phone.deviceID
        _ = try await world.scanMacCode()
        await world.model.closePairingAndWait()
        XCTAssertNil(world.model.pairing)
        XCTAssertEqual(world.cloud.sent(.pairingWithdrawal, from: phoneID).count, 1)
        XCTAssertTrue(world.cloud.sent(.pairingCancellation, from: phoneID).isEmpty)
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
    }

    func testCancelAfterTheCodeSendsACancellationAndTheMacEndsToo() async throws {
        let phoneID = try world.phone.deviceID
        let (flow, _) = try await world.reachCode()
        await flow.confirm()
        await world.model.closePairingAndWait()
        XCTAssertEqual(world.cloud.sent(.pairingCancellation, from: phoneID).count, 1)
        _ = try await world.mac.poll()
        let macPhase = await world.mac.pairingPhase
        XCTAssertEqual(macPhase, .ended(.cancelledByPeer))
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
        let macList = try await world.mac.pairedDevices()
        XCTAssertTrue(macList.isEmpty)
    }

    func testNoChallengeWithinSixtySecondsWithdrawsAndSaysNotToEnterACode() async throws {
        let phoneID = try world.phone.deviceID
        let flow = try await world.scanMacCode()
        world.clock.advance(by: 61)
        await flow.refresh()
        XCTAssertEqual(flow.stage, .failed(.noChallenge))
        XCTAssertFalse(flow.isSessionOpen)
        XCTAssertEqual(world.cloud.sent(.pairingWithdrawal, from: phoneID).count, 1)
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
    }

    func testTheMacCancellingEndsThePairing() async throws {
        let (flow, _) = try await world.reachCode()
        await world.mac.cancelPairing()
        await flow.refresh()
        XCTAssertEqual(flow.stage, .failed(.cancelledByMac))
        XCTAssertTrue(world.model.pairedMacs.isEmpty)
    }

    func testAnUnusableApprovalKeyLeadsToTheReset() async throws {
        let phone = try world.phone
        let (flow, _) = try await world.reachCode()
        phone.isUnusable = true
        await flow.confirm()
        XCTAssertEqual(world.model.stage, .unusableIdentity)
        XCTAssertNil(world.model.pairing)
    }

    func testSessionIsOpenOnlyBetweenTheScanAndTheOutcome() async throws {
        world.model.startPairing()
        let flow = try XCTUnwrap(world.model.pairing)
        XCTAssertFalse(flow.isSessionOpen)
        await world.model.closePairingAndWait()
        let (codeFlow, _) = try await world.reachCode()
        XCTAssertTrue(codeFlow.isSessionOpen)
    }
}

private extension PairedDeviceRegistry {
    func holdForAccountCheck(_ held: XCTestExpectation, release: DispatchSemaphore) {
        held.fulfill()
        XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
    }
}

final class PairingCodeDisplayTests: XCTestCase {
    func testPrintingAStageNeverRevealsTheCode() {
        let stage = PairingFlowModel.Stage.code(PairingCodeDisplay(digits: "123 456", macName: "Mac", confirmed: false))
        for text in [String(describing: stage), String(reflecting: stage), "\(stage)"] {
            XCTAssertFalse(text.contains("123"), text)
            XCTAssertFalse(text.contains("456"), text)
        }
    }
}
