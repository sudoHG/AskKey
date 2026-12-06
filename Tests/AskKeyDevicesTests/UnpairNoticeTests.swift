@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Removing a pairing that went through the automatic upgrade, the unpair notice a removal keeps until it
/// goes out, and what a removed peer may still answer (ADR 0014 → Revocation, #384).
final class UnpairNoticeTests: XCTestCase {
    private let pair = PairingID(rawValue: Data(repeating: 84, count: 16))!

    private func seedLegacy(_ other: SimulatedDevice, on device: SimulatedDevice) throws {
        let legacy = try DeviceCard(bytes: other.identity.legacyCardBytes(platform: other.platform, at: 1_800_000_000), legacy: true)
        var entry = PairedDevice(card: legacy, pairingID: pair, displayName: "Local name", pairedAt: device.clock.now())
        entry.isApprover = true
        try device.store.savePairedDeviceList(PairedDeviceList(devices: [entry]))
    }

    /// A pairing an earlier release created, upgraded by this build, with a delivery check answered afterwards.
    private func upgradedPair(_ h: DeviceHarness, phoneRemovalHook: PairedDeviceRemovalHook? = nil) async throws
        -> (mac: SimulatedDevice, phone: SimulatedDevice) {
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS, removalHook: phoneRemovalHook)
        try seedLegacy(phone, on: mac)
        try seedLegacy(mac, on: phone)
        for _ in 0..<3 {
            _ = try await phone.poll()
            _ = try await mac.poll()
        }
        let macEntry = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        let phoneEntry = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        XCTAssertTrue(macEntry.activeApprover)
        XCTAssertTrue(phoneEntry.activeApprover)
        XCTAssertNotNil(phoneEntry.receipt)
        XCTAssertFalse(phoneEntry.owesAcknowledgement(on: .iOS))
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        _ = try await phone.poll()
        _ = try await mac.poll()
        guard case .replied? = try mac.store.loadPairedDeviceList().device(phone.id)?.lastDeliveryCheck else {
            throw XCTSkip("the upgraded pairing did not answer its delivery check")
        }
        return (mac, phone)
    }

    // MARK: Section 1: the notice of an upgraded pairing

    func testRemovingAnUpgradedPairingTellsThePeerFromEitherSide() async throws {
        for removerIsMac in [false, true] {
            let h = DeviceHarness()
            let (mac, phone) = try await upgradedPair(h)
            let (remover, peer) = removerIsMac ? (mac, phone) : (phone, mac)
            let outcome = try await remover.messenger.removeDevice(peer.id)
            XCTAssertEqual(outcome, .sent, "remover is Mac: \(removerIsMac)")
            XCTAssertNotNil(h.transport.lastSent(.unpairNotice, from: remover.id))
            XCTAssertEqual(try remover.store.loadPairedDeviceList(), PairedDeviceList(), "nothing is kept once it went out")
            _ = try await peer.poll()
            XCTAssertNil(try peer.store.loadPairedDeviceList().device(remover.id), "remover is Mac: \(removerIsMac)")
        }
    }

    func testAnUnsentNoticeIsKeptWithTheRemovalAndALaterPollSendsIt() async throws {
        for removerIsMac in [false, true] {
            let h = DeviceHarness()
            let (mac, phone) = try await upgradedPair(h)
            let (remover, peer) = removerIsMac ? (mac, phone) : (phone, mac)
            h.transport.failNextSends(with: [.networkUnavailable])
            let removedAt = h.clock.now()
            let outcome = try await remover.messenger.removeDevice(peer.id)
            XCTAssertEqual(outcome, .deferred(.sendFailed))
            let kept = try remover.store.loadPairedDeviceList()
            XCTAssertNil(kept.device(peer.id))
            XCTAssertEqual(kept.unpairNotices, [PendingUnpairNotice(card: peer.card, pairingID: pair,
                                                                   expiresAt: UnixTime.date(UnixTime.seconds(removedAt) + 30 * 86_400))])
            XCTAssertEqual(try PairedDeviceList(serialized: kept.serialized(owner: remover.card), owner: remover.card), kept)

            // A failed send waits 30 seconds; then the next poll sends it, and it is forgotten.
            let early = try await remover.poll()
            XCTAssertEqual(early.unpairNotices, [])
            XCTAssertNotNil(try peer.store.loadPairedDeviceList().device(remover.id))
            h.clock.advance(by: 31)
            let retry = try await remover.poll()
            XCTAssertEqual(retry.unpairNotices, [.sent])
            XCTAssertEqual(retry.sentUnpairNotices, [pair])
            XCTAssertEqual(try remover.store.loadPairedDeviceList().unpairNotices, [])
            _ = try await peer.poll()
            XCTAssertNil(try peer.store.loadPairedDeviceList().device(remover.id), "remover is Mac: \(removerIsMac)")
            h.clock.advance(by: 31)
            let notices = h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
            await XCTAssertEqualAsync(try await remover.poll().unpairNotices, [])
            XCTAssertEqual(h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }, notices)
        }
    }

    func testAKeptNoticeWaitsForTrafficAndSurvivesARelaunch() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        phone.messenger.upgradeAccess.setAvailable(false)
        let outcome = try await phone.messenger.removeDevice(mac.id)
        XCTAssertEqual(outcome, .deferred(.trafficClosed))
        XCTAssertNil(h.transport.lastSent(.unpairNotice, from: phone.id))
        await XCTAssertEqualAsync(try await phone.poll().unpairNotices, [], "nothing goes out while traffic is closed")
        // A new process knows nothing of the removal but the kept notice.
        phone.restart()
        let report = try await phone.poll()
        XCTAssertEqual(report.unpairNotices, [.sent])
        _ = try await mac.poll()
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    func testACommittingMacKeepsItsNoticeForThePhonesNewCard() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seedLegacy(phone, on: mac)
        try seedLegacy(mac, on: phone)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        h.transport.dropping(.upgradeCommit)
        _ = try await mac.poll()
        h.transport.interceptor = nil
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .committing)
        h.transport.failNextSends(with: [.serviceUnavailable])
        await XCTAssertEqualAsync(try await mac.messenger.removeDevice(phone.id), .deferred(.sendFailed))
        XCTAssertEqual(try mac.store.loadPairedDeviceList().unpairNotices.first?.card, phone.card)
        h.clock.advance(by: 31)
        await XCTAssertEqualAsync(try await mac.poll().unpairNotices, [.sent])
        _ = try await phone.poll()
        XCTAssertNil(try phone.store.loadPairedDeviceList().device(mac.id), "the ready phone verified it with the Mac's new card")
    }

    func testAPeerThatNeverUpgradedGetsNoNoticeAndNothingIsKept() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seedLegacy(phone, on: mac)
        await XCTAssertEqualAsync(try await mac.messenger.removeDevice(phone.id), .abandoned(.peerNotUpgraded))
        XCTAssertEqual(try mac.store.loadPairedDeviceList(), PairedDeviceList())
        XCTAssertTrue(h.transport.sentEnvelopes.isEmpty)
    }

    func testAKeptNoticeEndsWithItsLifetime() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        let sent = h.transport.sentEnvelopes.count
        h.clock.advance(by: 30 * 86_400)
        await XCTAssertEqualAsync(try await phone.poll().unpairNotices, [.abandoned(.expired)])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices, [])
        XCTAssertEqual(h.transport.sentEnvelopes.count, sent)
    }

    func testAKeptNoticeIsNoEntryAndAnotherPairingSupersedesIt() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        var list = try phone.store.loadPairedDeviceList()
        XCTAssertNil(list.device(mac.id))
        XCTAssertFalse(list.needsUpgradePoll(on: .iOS))
        XCTAssertTrue(phone.messenger.upgradeAccess.isRevoked(pair))
        XCTAssertThrowsError(try phone.messenger.upgradeAccess.permit(for: pair))
        // A new pairing with the same Mac is not a key conflict, and the notice for the old pairing goes.
        let newPair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 85, count: 16)))
        try list.apply(.add(PairedDevice(card: mac.card, pairingID: newPair, displayName: "Mac", pairedAt: h.clock.now())))
        XCTAssertEqual(list.unpairNotices, [])
        // A stored notice under a listed pairing or device is refused, never read as an entry.
        let kept = try phone.store.loadPairedDeviceList()
        let entry = PairedDevice(card: mac.card, pairingID: pair, displayName: "Mac", pairedAt: h.clock.now())
        var forged = try PairedDeviceList(devices: [entry])
        forged.unpairNotices = kept.unpairNotices
        XCTAssertThrowsError(try PairedDeviceList(serialized: forged.serialized(owner: phone.card), owner: phone.card))
        XCTAssertThrowsError(try kept.serialized(), "a list without an owner keeps no notice")
    }

    // MARK: Section 2: a removed iPhone answers nothing

    func testARemovedPhoneAnswersNeitherACheckNorARequestWhileItsNoticeWaits() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        await XCTAssertEqualAsync(try await phone.messenger.removeDevice(mac.id), .deferred(.sendFailed))
        // The Mac never heard of the removal and still sends to the phone.
        let before = h.transport.sentEnvelopes.count
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        let check = try XCTUnwrap(h.transport.lastSent(.deliveryCheck, from: mac.id))
        let macEntry = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        let request = try mac.messenger.sealer.sealApprovalRequest(
            ApprovalVectorTests.vectorDisplay, bindingDigest: Data(repeating: 1, count: 32),
            deadline: h.clock.now().addingTimeInterval(120), launchTime: Date(timeIntervalSince1970: 1_799_000_000),
            offers: .denyOrAllowOnce, timedDuration: 0, to: macEntry)
        try await h.transport.send(request.sealed.envelope)
        // The extension's stateless verifier refuses both against the list the removal wrote.
        let list = try phone.store.loadPairedDeviceList()
        for envelope in [check, request.sealed.envelope] {
            XCTAssertEqual(try DeviceMessageVerifier(identity: phone.identity, list: list).verify(envelope, now: h.clock.now()),
                           .refused(.unknownSender))
        }
        // The app's messenger refuses both, and sends no reply, receipt or decision.
        let report = try await phone.poll()
        XCTAssertEqual(report.refusals, [.unknownSender, .unknownSender])
        XCTAssertEqual(h.transport.sentEnvelopes.dropFirst(before).filter { $0.sender == phone.id.text }, [])
        // Its retry sends the notice and nothing else.
        h.clock.advance(by: 31)
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.dropFirst(before).filter { $0.sender == phone.id.text }.map(\.kind),
                       [Int64(MessageKind.unpairNotice.rawValue)])
        _ = try await mac.poll()
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    func testACheckThatArrivesWhileTheRemovalIsWrittenGetsNoReply() async throws {
        let h = DeviceHarness(), gate = Gate()
        defer { gate.open() }
        let (mac, phone) = try await upgradedPair(h, phoneRemovalHook: { _ in await gate.wait() })
        h.transport.dropping(.unpairNotice, from: phone.id)
        let messenger = phone.messenger
        let removal = Task { try await messenger.removeDevice(mac.id) }
        try await gate.waitForArrivals(1)
        // Revoked, still listed: the removal's list write waits behind the cleanup hook.
        XCTAssertNotNil(try phone.store.loadPairedDeviceList().device(mac.id))
        let before = h.transport.sentEnvelopes.count
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        let during = try await phone.messenger.poll()
        XCTAssertEqual(during.processed, 0)
        gate.open()
        _ = try await removal.value
        let after = try await phone.poll()
        XCTAssertEqual(after.refusals, [.unknownSender])
        XCTAssertEqual(h.transport.sentEnvelopes.dropFirst(before).filter { $0.kind == Int64(MessageKind.deliveryCheckReply.rawValue) }, [])
    }

    // MARK: Section 3: repeated messages

    func testTheAcknowledgementSettlesWhenTheEntryChangedDuringItsSave() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seedLegacy(phone, on: mac)
        try seedLegacy(mac, on: phone)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        _ = try await mac.poll()
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.upgradeAcknowledgement.rawValue) { await gate.wait() } }
        _ = try await phone.messenger.poll()
        try await gate.waitForArrivals(1)
        // A delivery check, here written directly, changes the entry while CloudKit saves the acknowledgement.
        var list = try phone.store.loadPairedDeviceList()
        try list.apply(.recordReached(mac.id, pairingID: pair, at: h.clock.now()))
        try phone.store.savePairedDeviceList(list)
        gate.open()
        _ = await phone.messenger.settleUpgradeSends(until: .distantFuture)
        h.transport.beforeSubmission = nil
        let entry = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        XCTAssertFalse(entry.owesAcknowledgement(on: .iOS))
        XCTAssertNotNil(entry.lastReachedAt)
        let acknowledgements = h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.upgradeAcknowledgement.rawValue) }
        XCTAssertEqual(acknowledgements.count, 1)
        h.clock.advance(by: 31)
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.upgradeAcknowledgement.rawValue) },
                       acknowledgements, "nothing is sent again")
    }

    func testARepeatedAcknowledgementIsNeverRefusedAsReplayed() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        let acknowledgement = try XCTUnwrap(h.transport.lastSent(.upgradeAcknowledgement, from: phone.id))
        for _ in 0..<2 {
            h.transport.insert(acknowledgement, intoInboxOf: mac.id)
            let report = try await mac.poll()
            XCTAssertEqual(report.refusals, [])
            XCTAssertEqual(report.outcomes[acknowledgement.recordName], .processed)
        }
        XCTAssertTrue(try mac.store.loadPairedDeviceList().device(phone.id)?.activeApprover == true)
    }
}
