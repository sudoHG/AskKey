import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

/// Revocation, account changes and storage failures that interleave with
/// sending, polling and launching.
@MainActor
final class ApprovalRaceTests: XCTestCase {
    private var world: TestWorld!

    override func setUp() async throws {
        world = TestWorld()
        await world.setUpPhone()
        try await world.pair()
    }

    override func tearDown() async throws {
        world = nil
    }

    private var macID: String { world.macIdentity.deviceID.text }
    private nonisolated static let decisionKind = Int64(MessageKind.approvalDecision.rawValue)

    private func receive() async throws -> String {
        let sealed = try await world.sendRequest()
        await world.model.processInbox()
        return sealed.sealed.messageID.text
    }

    func testRemovingTheMacDuringASendKeepsTheNextStoredDecisionFromLeaving() async throws {
        try await removeDuringDecisionRetry(afterSubmission: false)
    }

    func testRemovalAfterSubmissionLeavesOnlyTheAlreadySubmittedDecisionInTheInbox() async throws {
        try await removeDuringDecisionRetry(afterSubmission: true)
    }

    private func removeDuringDecisionRetry(afterSubmission: Bool) async throws {
        let first = try await receive()
        let second = try await receive()
        world.cloud.failSends { $0.kind == Self.decisionKind }
        await world.model.decide(.allowOnce, requestID: first)
        await world.model.decide(.allowOnce, requestID: second)
        XCTAssertEqual(try world.decisionAttempts().count, 2)
        world.cloud.failSends(where: nil)
        let fired = Box(false)
        let remove: @Sendable (DeviceEnvelope) async -> Void = { [model = world.model, macID] envelope in
            guard envelope.kind == Self.decisionKind, !fired.value else { return }
            fired.value = true
            await model.removeMac(id: macID)
        }
        if afterSubmission { world.cloud.afterSubmission = remove } else { world.cloud.sendHook = remove }
        world.clock.advance(by: 2)
        await world.model.processInbox()
        XCTAssertTrue(fired.value)
        XCTAssertEqual(try world.decisionAttempts().count, afterSubmission ? 3 : 2,
                       "only a retry already handed to the database can leave")
        let delivered = world.cloud.records(in: world.macIdentity.deviceID).filter { $0.kind == Self.decisionKind }
        XCTAssertEqual(delivered.count, afterSubmission ? 1 : 0)
        XCTAssertTrue(world.model.requests.isEmpty)
    }

    /// The pairing is refused and its requests dropped before the messenger
    /// reads the list, so nothing waits between Remove and the refusal.
    func testRemovalStopsThisIPhoneBeforeTheMessengerReadsTheList() async throws {
        let id = try await receive()
        world.cloud.failSends { $0.kind == Self.decisionKind }
        await world.model.decide(.allowOnce, requestID: id)
        XCTAssertEqual(try world.decisionAttempts().count, 1)
        world.keychain.unreadableAccounts = ["paired-devices"]
        let removed = await world.model.removeMac(id: macID)
        XCTAssertFalse(removed, "the messenger could not read the list")
        XCTAssertTrue(world.model.requests.isEmpty)
        XCTAssertEqual(try world.model.listStore.revokedPairings(), [try XCTUnwrap(world.model.knownList?.devices.first?.pairingID)])
        world.keychain.unreadableAccounts = []
        world.cloud.failSends(where: nil)
        world.clock.advance(by: 2)
        await world.model.processInbox()
        XCTAssertEqual(try world.decisionAttempts().count, 1, "the stored decision is never sent again")
        XCTAssertEqual(world.model.pairedMacs.map(\.isApprover), [false])
        let retried = await world.model.removeMac(id: macID)
        XCTAssertTrue(retried)
        XCTAssertTrue(try world.model.listStore.revokedPairings().isEmpty)
    }

    func testRemovingTheMacDropsItsUnsentReceipts() async throws {
        let phoneID = try world.phone.deviceID
        world.cloud.failSends { $0.kind == Int64(MessageKind.approvalReceipt.rawValue) }
        _ = try await receive()
        XCTAssertEqual(world.model.outbox.count, 1)
        let attempts = world.cloud.sent(.approvalReceipt, from: phoneID).count
        await world.model.removeMac(id: macID)
        XCTAssertTrue(world.model.outbox.isEmpty)
        world.cloud.failSends(where: nil)
        world.clock.advance(by: 2)
        await world.model.processInbox()
        XCTAssertEqual(world.cloud.sent(.approvalReceipt, from: phoneID).count, attempts)
    }

    func testTheDecisionIsStoredBeforeItsFirstSend() async throws {
        let id = try await receive()
        let storedAtSend = Box<Bool?>(nil)
        world.cloud.sendHook = { [store = world.approvalStore] envelope in
            guard envelope.kind == Self.decisionKind else { return }
            storedAtSend.value = store.stored.requests.first?.decision?.envelope.body == envelope.body
        }
        await world.model.decide(.deny, requestID: id)
        XCTAssertEqual(storedAtSend.value, true)
    }

    func testAuthenticationFailureClosesTheGateWhileThePhoneRechecks() async throws {
        let access = world.model.deviceAccess, cloud = world.cloud
        let permit = try access.permit()
        let entered = expectation(description: "authentication failure started account recheck")
        let (wait, release) = AsyncStream<Void>.makeStream()
        cloud.zoneFetchError = .notAuthenticated
        cloud.callHook = { call in
            if call.kind == .accountState {
                entered.fulfill()
                for await _ in wait {}
            }
        }
        let poll = Task { await world.model.processInbox() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertFalse(permit.isValid)
        XCTAssertThrowsError(try access.permit())
        release.finish()
        _ = await poll.value
        await fulfillmentOfAccountRecovery(access)
        XCTAssertTrue(try access.permit().isValid)
        XCTAssertFalse(permit.invalidateFailingAccount())
    }

    func testUnauthenticatedDecisionRechecksTheAccountAndStopsTheSealedRetry() async throws {
        let id = try await receive()
        let original = try world.model.deviceAccess.permit()
        world.cloud.failSends(with: .notAuthenticated) { $0.kind == Self.decisionKind }
        await world.model.decide(.deny, requestID: id)
        XCTAssertFalse(original.isValid)
        XCTAssertTrue(try world.model.deviceAccess.permit().isValid)
        XCTAssertEqual(try world.decisionAttempts().count, 1)
        world.cloud.failSends(where: nil)
        world.clock.advance(by: 2)
        await world.model.processInbox()
        XCTAssertEqual(try world.decisionAttempts().count, 1)
    }

    private func fulfillmentOfAccountRecovery(_ access: DeviceUpgradeAccess) async {
        let deadline = Date().addingTimeInterval(2)
        while (try? access.token()) == nil, Date() < deadline { await Task.yield() }
    }

    func testAStaleMessengerCannotStoreARequestAfterAnAccountChange() async throws {
        let services = try XCTUnwrap(world.model.services)
        let sealed = try await world.sealRequest()
        let list = try await services.registry.list()
        guard case .approval(let message) = try DeviceMessageVerifier(identity: try world.phone, list: list)
            .verify(sealed.sealed.envelope, now: world.clock.now()) else { return XCTFail("the request should verify") }
        world.cloud.accountState = .available(userRecordName: "_user-b")
        await world.model.refreshAccount()
        XCTAssertEqual(services.generation, 1)
        let stale = await world.model.handleApproval(message, permit: try DeviceUpgradeAccess(enabled: true).permit(), generation: 0)
        XCTAssertEqual(stale, .failed)
        let foreign = await world.model.handleApproval(message, permit: try DeviceUpgradeAccess(enabled: true).permit(), generation: 1)
        XCTAssertEqual(foreign, .failed)
        XCTAssertTrue(world.model.requests.isEmpty)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        await world.model.refreshAccount()
        let replaced = await world.model.handleApproval(message, permit: try DeviceUpgradeAccess(enabled: true).permit(), generation: 0)
        XCTAssertEqual(replaced, .failed)
        let foreignPermit = try DeviceUpgradeAccess(enabled: true).permit(for: message.pairingID)
        let wrongGate = await world.model.handleApproval(message, permit: foreignPermit, generation: 1)
        XCTAssertEqual(wrongGate, .failed)
        let permit = try world.model.deviceAccess.permit(for: message.pairingID)
        let current = await world.model.handleApproval(message, permit: permit, generation: 1)
        XCTAssertEqual(current, .processed)
    }

    func testAStateSavedUnderAnotherAccountIsDroppedAtLaunch() async throws {
        _ = try await receive()
        XCTAssertNotNil(world.approvalStore.storedData)
        // The account changed, and deleting the stored state failed.
        var old = world.approvalStore.stored
        old.account = "_user-b"
        try world.approvalStore.save(old)
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertTrue(relaunched.requests.isEmpty)
        XCTAssertNil(world.approvalStore.storedData)
    }

    func testConflictingCachedAccountCannotDiscardAPairedMacsStoredRequest() async throws {
        let id = try await receive()
        world.localState.inboxPosition = InboxPosition(userRecordName: "_user-b", token: Data([1]))
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.requests.map(\.id), [id])
        XCTAssertEqual(world.localState.inboxPosition, InboxPosition(userRecordName: "_user-a", token: nil))
    }

    func testAStoreThatCannotBeReadIsNeverOverwritten() async throws {
        _ = try await receive()
        let stored = try XCTUnwrap(world.approvalStore.storedData)
        world.approvalStore.readsFail = true
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        try await world.sendRequest()
        await relaunched.becameActive()
        XCTAssertTrue(relaunched.requests.isEmpty)
        XCTAssertEqual(world.approvalStore.storedData, stored, "nothing is written over the unreadable state")
        XCTAssertEqual(world.cloud.records(in: try world.phone.deviceID).count, 1, "the new request stays in the inbox")
        world.approvalStore.readsFail = false
        await relaunched.processInbox()
        await relaunched.processInbox()
        XCTAssertEqual(relaunched.requests.count, 2)
    }

    func testAFailingInboxDoesNotStopADueDecisionFromBeingResent() async throws {
        let id = try await receive()
        world.cloud.failSends { $0.kind == Self.decisionKind }
        await world.model.decide(.deny, requestID: id)
        world.cloud.failSends(where: nil)
        world.cloud.zoneFetchesFail = true
        world.clock.advance(by: 2)
        await world.model.processInbox()
        XCTAssertEqual(try world.decisionAttempts().count, 2)
        XCTAssertEqual(world.card?.phase(at: world.clock.now()), .waiting(.deny))
    }

    func testADenyRequiresVerifiedAccountBeforeItCanBeStoredAndSent() async throws {
        let id = try await receive()
        world.cloud.accountState = .temporarilyUnavailable
        world.cloud.failSends { $0.kind == Self.decisionKind }
        await world.model.decide(.deny, requestID: id)
        XCTAssertEqual(world.model.decisionProblems[id], .account)
        XCTAssertTrue(try world.decisionAttempts().isEmpty)
        world.cloud.accountState = .available(userRecordName: "_user-a")
        world.cloud.failSends(where: nil)
        world.clock.advance(by: 2)
        await world.model.processInbox()
        await world.model.decide(.deny, requestID: id)
        XCTAssertEqual(world.card?.phase(at: world.clock.now()), .waiting(.deny))
    }

    func testAnIdentityErrorWhileReopeningKeepsTheStoredState() async throws {
        _ = try await receive()
        let stored = try XCTUnwrap(world.approvalStore.storedData)
        let phone = try world.phone
        phone.isUnusable = true
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .unusableIdentity)
        XCTAssertEqual(world.approvalStore.storedData, stored)
    }

    func testStoredRequestsAreCappedPerMacFinishedOnesIncluded() async throws {
        for _ in 0..<2 {
            var sealed: [SealedApprovalRequest] = []
            for _ in 0..<16 { sealed.append(try await world.sendRequest()) }
            await world.model.processInbox()
            for request in sealed { try await world.sendClosed(.decidedOnMac, for: request) }
            await world.model.processInbox()
        }
        XCTAssertEqual(world.approvalStore.stored.requests.count, 32)
        try await world.sendRequest()
        await world.model.processInbox()
        XCTAssertEqual(world.approvalStore.stored.requests.count, 32)
    }

    // MARK: Notifications

    func testANotificationOfARequestDeletedAtLaunchIsRemoved() async throws {
        let id = try await receive()
        world.clock.advance(by: 601)
        world.notifications.delivered = [PushHint(recordName: id, arrivedAt: world.clock.now().addingTimeInterval(-500),
                                                  notificationIdentifier: "old")]
        let relaunched = AppModel(environment: world.environment)
        await relaunched.start()
        await relaunched.becameActive()
        XCTAssertTrue(world.notifications.removedIdentifiers.contains("old"))
    }

    func testEveryNotificationOfARequestIsRemovedWhenItSettles() async throws {
        let phoneID = try world.phone.deviceID
        let sealed = try await world.sendRequest()
        let id = sealed.sealed.messageID.text
        await world.model.receivedPush(userInfo: TestWorld.alertPush(for: phoneID, record: id), arrivedAt: world.clock.now(),
                                       notificationIdentifier: nil)
        world.notifications.delivered = [
            PushHint(recordName: id, arrivedAt: world.clock.now(), notificationIdentifier: "first"),
            PushHint(recordName: id, arrivedAt: world.clock.now(), notificationIdentifier: "second"),
        ]
        await world.model.becameActive()
        XCTAssertEqual(world.model.requests.count, 1)
        try await world.sendClosed(.expired, for: sealed)
        await world.model.processInbox()
        XCTAssertEqual(Set(world.notifications.removedIdentifiers), ["first", "second"])
    }
}
