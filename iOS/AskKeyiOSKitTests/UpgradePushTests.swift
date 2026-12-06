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
        await handling.value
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
        await relaunched.handleBackgroundPush(userInfo: hint(pair), arrivedAt: w.clock.now())
        XCTAssertEqual(relaunched.stage, .ready)
        XCTAssertEqual(relaunched.pairedMacs.first?.phase, .ready)
        XCTAssertEqual(w.cloud.sent(.upgradeReady, from: pair.phone.deviceID).count, 1)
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
        await w.model.handleBackgroundPush(userInfo: hint(pair), arrivedAt: arrivedAt)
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
