@testable import AskKeyDevices
import XCTest
@testable import AskKeyiOSKit

/// A background push wakes the app for a short time. An upgrade step that wake produced, including
/// one queued behind a resend that was still saving, reaches CloudKit before the push is reported
/// handled, within a bounded wait; past it, the saved step goes out at the next wake (ADR 0015).
@MainActor
final class UpgradePushTests: XCTestCase {
    private struct Pair {
        let world: TestWorld
        let phone: SoftwareIdentity
        let mac: DeviceMessenger
    }

    /// The phone with a legacy Mac entry, launched and published, and the Mac's Offer in its inbox.
    private func offeredPair() async throws -> Pair {
        let w = TestWorld(), mac = SoftwareIdentity()
        let made = try w.identities.create()
        let phone = try XCTUnwrap(made.identity as? SoftwareIdentity)
        w.localState.inboxPosition = InboxPosition(userRecordName: "_user-a", token: nil)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 81, count: 16)))
        func oldEntry(_ identity: SoftwareIdentity, _ role: DevicePlatform) throws -> PairedDevice {
            let card = try DeviceCard(bytes: identity.oldCard(platform: role), legacy: true)
            var entry = PairedDevice(card: card, pairingID: pair, displayName: "Local name", pairedAt: w.clock.now())
            entry.isApprover = true
            return entry
        }
        try w.keychain.setData(made.blobs.message, for: DeviceKeychainAccount.messageKey)
        try w.keychain.setData(made.blobs.agreement, for: DeviceKeychainAccount.agreementKey)
        try w.keychain.setData(made.blobs.approval, for: DeviceKeychainAccount.approvalKey)
        try w.keychain.setData(PairedDeviceList(devices: [oldEntry(mac, .macOS)]).serialized(), for: DeviceKeychainAccount.pairedDevices)
        let store = InMemoryListStore(owner: try XCTUnwrap(mac.makeBlobs(platform: .macOS).hybrid?.card))
        try store.savePairedDeviceList(PairedDeviceList(devices: [oldEntry(phone, .iOS)]))
        let messenger = DeviceMessenger(identity: mac, platform: .macOS, registry: PairedDeviceRegistry(store: store),
                                        transport: w.cloud.transport(for: mac.deviceID), clock: w.clock, upgradeAccess: .init(enabled: true))
        await w.model.start()
        await w.model.processInbox()
        try await drain(w.model.services?.messenger)
        XCTAssertFalse(w.cloud.sent(.cardPublication, from: phone.deviceID).isEmpty)
        _ = try await messenger.poll()
        try await drain(messenger)
        XCTAssertFalse(w.cloud.records(in: phone.deviceID).isEmpty, "the Mac's Offer waits in the phone's inbox")
        return Pair(world: w, phone: phone, mac: messenger)
    }

    private func drain(_ messenger: DeviceMessenger?) async throws {
        let messenger = try XCTUnwrap(messenger)
        _ = await messenger.settleUpgradeSends(until: .distantFuture)
    }

    private func hint(_ pair: Pair) -> [AnyHashable: Any] {
        TestWorld.alertPush(for: pair.phone.deviceID, record: "hint")
    }

    /// #384: a pairing an earlier release created, upgraded by this build with the app's own list store,
    /// then removed on the iPhone, tells the Mac, which removes the iPhone.
    func testRemovingAnUpgradedMacTellsIt() async throws {
        let pair = try await offeredPair(), w = pair.world
        for _ in 0..<2 {
            await w.model.processInbox()
            try await drain(w.model.services?.messenger)
            _ = try await pair.mac.poll()
            try await drain(pair.mac)
        }
        XCTAssertEqual(w.model.pairedMacs.first?.phase, .active)
        let macEntry = try await pair.mac.pairedDevices().first
        XCTAssertEqual(macEntry?.phase, .active)
        let removed = await w.model.removeMac(id: pair.mac.deviceID.text)
        XCTAssertTrue(removed)
        guard case .removed(_, true)? = w.model.listNotice else {
            return XCTFail("the Mac was not told: \(String(describing: w.model.listNotice))")
        }
        XCTAssertEqual(w.cloud.sent(.unpairNotice, from: pair.phone.deviceID).count, 1)
        _ = try await pair.mac.poll()
        let macList = try await pair.mac.pairedDevices()
        XCTAssertTrue(macList.isEmpty)
    }

    /// Review round 2: a kept unpair notice whose save is slow delays neither the check of a tapped request
    /// from another Mac nor a decision on it; the pass still waits for the notice before it returns.
    func testASlowKeptNoticeDelaysNoTappedRequestOrDecision() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        try await w.pair()
        let other = w.makeMac(name: "Other Mac")
        try await w.pair(other)
        w.cloud.failSends { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
        await w.model.removeMac(id: w.macIdentity.deviceID.text)
        w.cloud.failSends(where: nil)
        w.clock.advance(by: 31)
        let name = try await w.sendRequest(from: other).sealed.messageID.text
        let gate = PushGate()
        defer { gate.open() }
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.unpairNotice.rawValue) { await gate.wait() }
        }
        let phoneID = try w.phone.deviceID
        let tapped = Task {
            await w.model.receivedPush(userInfo: TestWorld.alertPush(for: phoneID, record: name), arrivedAt: w.clock.now(),
                                       notificationIdentifier: "tapped", opened: true)
        }
        try await gate.waitForArrivals(1)
        for _ in 0..<400 where w.model.uncheckedRequests.contains(name) || !w.model.requests.contains(where: { $0.id == name }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(w.model.uncheckedRequests.contains(name), "the request was checked while the notice waited")
        await w.model.decide(.deny, requestID: name)
        XCTAssertEqual(try w.decisionAttempts().count, 1, "the decision went out while the notice waited")
        gate.open()
        _ = await tapped.value
        await w.model.noticeWork?.value
        XCTAssertEqual(w.cloud.sent(.unpairNotice, from: phoneID).count, 2)
    }

    /// Review round 3: an earlier pass left a kept notice's save stalled. A request tapped afterwards is still
    /// checked by its own pass, and its decision and receipt go out; a background push meanwhile processes
    /// its record and does not wait for the notice it did not start.
    func testAStalledNoticeFromAnEarlierPassHoldsBackNoTapOrBackgroundPush() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        try await w.pair()
        let other = w.makeMac(name: "Other Mac")
        try await w.pair(other)
        w.cloud.failSends { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
        await w.model.removeMac(id: w.macIdentity.deviceID.text)
        w.cloud.failSends(where: nil)
        w.clock.advance(by: 31)
        let gate = PushGate()
        defer { gate.open() }
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.unpairNotice.rawValue) { await gate.wait() }
        }
        let phoneID = try w.phone.deviceID
        // The earlier pass returns while its notice save stalls.
        await w.model.processInbox()
        try await gate.waitForArrivals(1)
        XCTAssertNil(w.model.inboxWork)
        let name = try await w.sendRequest(from: other).sealed.messageID.text
        await w.model.receivedPush(userInfo: TestWorld.alertPush(for: phoneID, record: name), arrivedAt: w.clock.now(),
                                   notificationIdentifier: "tapped", opened: true)
        XCTAssertFalse(w.model.uncheckedRequests.contains(name), "the tapped request's own pass checked it")
        await w.model.decide(.deny, requestID: name)
        XCTAssertEqual(try w.decisionAttempts().count, 1)
        XCTAssertFalse(w.cloud.sent(.approvalReceipt, from: phoneID).isEmpty)
        let pushed = try await w.sendRequest(from: other).sealed.messageID.text
        let outcome = await w.model.handleBackgroundPush(userInfo: TestWorld.alertPush(for: phoneID, record: pushed),
                                                         arrivedAt: w.clock.now())
        XCTAssertEqual(outcome, .newData)
        XCTAssertTrue(w.model.requests.contains { $0.id == pushed })
        gate.open()
        await w.model.noticeWork?.value
        XCTAssertEqual(w.cloud.sent(.unpairNotice, from: phoneID).count, 2)
    }

    /// Review round 4: a background push's own notice pass ends while the push still waits for its Ready
    /// save. A foreground poll then starts a new notice pass that stalls. The push waits only for its own
    /// pass, so it does not fail at its deadline.
    func testABackgroundPushDoesNotWaitForANoticePassALaterPollStarted() async throws {
        let pair = try await offeredPair(), w = pair.world
        // A second, upgraded Mac on the list, removed while its notice cannot go out.
        let other = SoftwareIdentity()
        let card = try XCTUnwrap(other.makeBlobs(platform: .macOS).hybrid?.card)
        var entry = PairedDevice(card: card, pairingID: try XCTUnwrap(PairingID(rawValue: Data(repeating: 82, count: 16))),
                                 displayName: "Other Mac", pairedAt: w.clock.now())
        entry.isApprover = true
        let store = w.model.listStore
        var list = try store.loadPairedDeviceList()
        try list.apply(.add(entry))
        try store.savePairedDeviceList(list)
        await w.model.refreshList()
        w.cloud.failSends { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
        await w.model.removeMac(id: card.deviceID.text)
        w.cloud.failSends(where: nil)
        XCTAssertEqual(try store.loadPairedDeviceList().unpairNotices.count, 1)
        let ready = PushGate(), notice = PushGate()
        defer { ready.open(); notice.open() }
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.upgradeReady.rawValue) { await ready.wait() }
            if envelope.kind == Int64(MessageKind.unpairNotice.rawValue) { await notice.wait() }
        }
        // The push's own notice pass finds nothing due and ends; its Ready save waits.
        let arrival = w.clock.now().addingTimeInterval(40)
        let handling = Task { await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: arrival) }
        try await ready.waitForArrivals(1)
        // The push's inbox pass is over and it has taken the notice passes of its wake.
        for _ in 0..<400 where w.model.inboxWork != nil || !w.model.wakeNoticeTasks.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertNil(w.model.inboxWork)
        XCTAssertTrue(w.model.wakeNoticeTasks.isEmpty)
        // A foreground poll starts a new notice pass, now due, whose save stalls.
        w.clock.advance(by: 31)
        await w.model.processInbox()
        try await notice.waitForArrivals(1)
        ready.open()
        let outcome = await handling.value
        XCTAssertEqual(outcome, .newData)
        notice.open()
        await w.model.noticeWork?.value
    }

    /// The push's pass resends the card publication, which CloudKit holds, and queues Ready behind it.
    func testABackgroundPushReturnsOnlyOnceItsQueuedReadyReachedCloudKit() async throws {
        let pair = try await offeredPair(), w = pair.world, gate = PushGate()
        w.clock.advance(by: 31)
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.cardPublication.rawValue) { await gate.wait() }
        }
        let handling = Task { await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now()) }
        try await gate.waitForArrivals(1)
        for _ in 0..<400 where w.model.pairedMacs.first?.phase != .ready {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(w.model.pairedMacs.first?.phase, .ready)
        XCTAssertTrue(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).isEmpty, "Ready waits behind the publication")
        gate.open()
        let outcome = await handling.value
        XCTAssertEqual(outcome, .newData)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1,
                       "Ready reached CloudKit before the push was reported handled")
    }

    /// A push that launches the app from cold restores the identity, fetches the Offer and sends Ready
    /// before it returns.
    func testAColdBackgroundPushLaunchesAndAnswersTheOffer() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.clock.advance(by: 31)
        let relaunched = AppModel(environment: w.environment)
        XCTAssertEqual(relaunched.stage, .starting)
        let outcome = await relaunched.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(outcome, .newData)
        XCTAssertEqual(relaunched.stage, .ready)
        XCTAssertEqual(relaunched.pairedMacs.first?.phase, .ready)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
    }

    /// Review round 4: a cold push that finds the keychain unreadable, as before the first unlock, does
    /// not end the launch for the rest of the process. It reports a failed fetch; a later call (here the
    /// protected-data callback's `start()`, then the next push) restores the identity and answers the Offer.
    func testAPushAfterAnUnreadableKeychainRestoresTheIdentityAndAnswersTheOffer() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.clock.advance(by: 31)
        let relaunched = AppModel(environment: w.environment)
        w.keychain.unreadableAccounts = [DeviceKeychainAccount.deletion]
        let unreadable = await relaunched.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(unreadable, .failed)
        XCTAssertEqual(relaunched.welcomeStep, .failed(.keychainFailed))
        XCTAssertNil(relaunched.services)
        await relaunched.start()
        XCTAssertEqual(relaunched.welcomeStep, .failed(.keychainFailed), "still unreadable: tried again and failed again")
        w.keychain.unreadableAccounts = []
        let restored = await relaunched.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(restored, .newData)
        XCTAssertEqual(relaunched.stage, .ready)
        XCTAssertEqual(relaunched.pairedMacs.first?.phase, .ready)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
        await relaunched.start()
        XCTAssertEqual(relaunched.stage, .ready, "a restored launch is not run again")
    }

    /// Review round 5: the fetch result follows what the wake did. Answering the Offer is new data; a
    /// duplicate push that finds the inbox empty and sends nothing is no data; a failed zone fetch, and a
    /// pass whose account check leaves traffic closed before the fetch, are failed fetches.
    func testTheFetchResultFollowsWhatTheWakeDid() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.clock.advance(by: 31)
        let answered = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(answered, .newData)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
        let duplicate = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(duplicate, .noData)
        w.cloud.zoneFetchesFail = true
        let failedFetch = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(failedFetch, .failed)
        w.cloud.zoneFetchesFail = false
        w.cloud.accountState = .temporarilyUnavailable
        w.model.deviceAccess.invalidateAccount()
        w.cloud.clearCalls()
        let closed = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(closed, .failed)
        XCTAssertFalse(w.cloud.calls(by: pair.phone.deviceID).contains(.zoneFetch))
    }

    /// Review round 5: a Ready save still out at the deadline leaves the wake unfinished, and Ready goes
    /// out once the save ends.
    func testAReadySaveStillOutAtTheDeadlineIsAFailedFetch() async throws {
        let pair = try await offeredPair(), w = pair.world, gate = PushGate()
        w.clock.advance(by: 31)
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.upgradeReady.rawValue) { await gate.wait() }
        }
        let arrivedAt = w.clock.now().addingTimeInterval(0.3 - AppModel.backgroundPushBudget)
        let outcome = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: arrivedAt)
        XCTAssertEqual(outcome, .failed)
        try await gate.waitForArrivals(1)
        gate.open()
        try await drain(w.model.services?.messenger)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
    }

    /// A push this device cannot read as its own is reported as no data, without a fetch.
    func testAPushForAnotherDeviceReportsNoData() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.cloud.clearCalls()
        let other = TestWorld.alertPush(for: SoftwareIdentity().deviceID, record: "hint")
        let outcome = await w.model.handleBackgroundPush(userInfo: other, arrivedAt: w.clock.now())
        XCTAssertEqual(outcome, .noData)
        XCTAssertFalse(w.cloud.calls(by: pair.phone.deviceID).contains(.zoneFetch))
    }

    // MARK: The one rule for the result (confirmation round)

    /// A hint for another device is no data at once, even while this phone's own save is still out.
    func testAnIgnoredPushDoesNotWaitForThisPhonesSends() async throws {
        let pair = try await offeredPair(), w = pair.world, gate = PushGate()
        w.clock.advance(by: 31)
        w.cloud.sendHook = { envelope in
            if envelope.kind == Int64(MessageKind.cardPublication.rawValue) { await gate.wait() }
        }
        _ = await w.model.processInbox()
        try await gate.waitForArrivals(1)
        let other = TestWorld.alertPush(for: SoftwareIdentity().deviceID, record: "hint")
        // Were it to wait for the held save, it would reach this deadline and fail.
        let arrivedAt = w.clock.now().addingTimeInterval(2 - AppModel.backgroundPushBudget)
        let outcome = await w.model.handleBackgroundPush(userInfo: other, arrivedAt: arrivedAt)
        XCTAssertEqual(outcome, .noData)
        gate.open()
        try await drain(w.model.services?.messenger)
    }

    /// A resend that finds its record already saved in the Mac's inbox is delivered, not created: a
    /// duplicate push that only resent Ready is no data.
    func testAResendOfAnAlreadySavedRecordIsNoData() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.clock.advance(by: 31)
        let answered = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(answered, .newData)
        w.clock.advance(by: 31)
        let resent = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 2, "Ready was resent")
        XCTAssertEqual(resent, .noData)
    }

    /// A record CloudKit could not read is a failed fetch, even when the wake also resent a card.
    func testARecordThatCouldNotBeReadIsAFailedFetch() async throws {
        let pair = try await offeredPair(), w = pair.world
        w.clock.advance(by: 31)
        let offer = try XCTUnwrap(w.cloud.records(in: pair.phone.deviceID).first?.recordName)
        w.cloud.unreadableRecordNames = [offer]
        let outcome = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(outcome, .failed)
        w.cloud.unreadableRecordNames = []
        let retried = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(retried, .newData, "the token stayed behind the record, so the next pass reads it")
    }

    /// A push that arrives during a pass waits for the follow-up pass it asked for. When that one fails,
    /// the failure decides, even though the first pass processed the Offer.
    func testAFailedFollowUpPassDecidesOverAnEarlierProcessedRecord() async throws {
        let pair = try await offeredPair(), w = pair.world, gate = PushGate(), fetches = FetchCount()
        w.clock.advance(by: 31)
        w.cloud.callHook = { [cloud = w.cloud] call in
            guard call.kind == .zoneFetch else { return }
            if fetches.next() == 1 { await gate.wait() } else { cloud.zoneFetchesFail = true }
        }
        let foreground = Task { await w.model.processInbox() }
        try await gate.waitForArrivals(1)
        let push = Task { await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now()) }
        for _ in 0..<400 where !w.model.pollAgain {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(w.model.pollAgain, "the push joined the running pass")
        gate.open()
        let outcome = await push.value
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(fetches.count, 2)
        XCTAssertEqual(w.model.pairedMacs.first?.phase, .ready, "the first pass processed the Offer")
        _ = await foreground.value
        w.cloud.callHook = nil
        w.cloud.zoneFetchesFail = false
    }

    /// One deadline from arrival bounds the whole handling: a fetch that does not answer cannot hold the
    /// push past it, and a later pass answers the Offer.
    func testAPushReturnsAtItsDeadlineWhileTheFetchHangs() async throws {
        let pair = try await offeredPair(), w = pair.world, gate = PushGate()
        w.clock.advance(by: 31)
        w.cloud.callHook = { call in
            if call.kind == .zoneFetch { await gate.wait() }
        }
        // The push arrived almost the whole budget ago.
        let arrivedAt = w.clock.now().addingTimeInterval(0.05 - AppModel.backgroundPushBudget)
        let outcome = await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: arrivedAt)
        XCTAssertEqual(outcome, .failed)
        try await gate.waitForArrivals(1)
        XCTAssertTrue(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).isEmpty)
        w.cloud.callHook = nil
        gate.open()
        await w.model.processInbox()
        try await drain(w.model.services?.messenger)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
    }

    /// ADR 0015: traffic that closes after the pass began, here while the inbox is prepared, skips the
    /// zone fetch and logs that once.
    func testTrafficThatClosesBeforeTheZoneFetchLogsTheSkippedPollOnce() async throws {
        let w = TestWorld()
        await w.setUpPhone()
        await w.model.processInbox()
        let phone = try w.phone
        let access = w.model.deviceAccess
        access.invalidateAccount()
        w.cloud.callHook = { call in
            if call.kind == .prepareInbox { access.invalidateAccount() }
        }
        w.cloud.clearCalls()
        let skipped = w.traffic.all.filter { $0 == .pollSkippedGateClosed }.count
        await w.model.processInbox()
        XCTAssertTrue(w.cloud.calls(by: phone.deviceID).contains(.prepareInbox))
        XCTAssertFalse(w.cloud.calls(by: phone.deviceID).contains(.zoneFetch))
        XCTAssertEqual(w.traffic.all.filter { $0 == .pollSkippedGateClosed }.count, skipped + 1)
        w.cloud.callHook = nil
    }
}

/// Holds callers until the test opens it, counting arrivals.
private final class PushGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock {
                arrivals += 1
                if opened { return true }
                waiting.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let resumed = lock.withLock {
            opened = true
            defer { waiting = [] }
            return waiting
        }
        resumed.forEach { $0.resume() }
    }

    func waitForArrivals(_ count: Int) async throws {
        for _ in 0..<400 where lock.withLock({ arrivals }) < count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThanOrEqual(lock.withLock { arrivals }, count)
    }
}

/// Counts zone fetches across the hook's calls.
private final class FetchCount: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }

    func next() -> Int {
        lock.withLock {
            calls += 1
            return calls
        }
    }
}
