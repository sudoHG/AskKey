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
            XCTFail("the upgraded pairing did not answer its delivery check")
            throw DeviceMessengerError.unknownDevice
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

            // A failed send waits 30 seconds; then the next pass sends it, and it is forgotten.
            let early = try await remover.pass().notices
            XCTAssertEqual(early.events, [])
            XCTAssertNotNil(try peer.store.loadPairedDeviceList().device(remover.id))
            h.clock.advance(by: 31)
            let retry = try await remover.pass().notices
            XCTAssertEqual(retry.events, [.sent])
            XCTAssertEqual(retry.sent, [pair])
            XCTAssertTrue(retry.createdRecord)
            XCTAssertEqual(try remover.store.loadPairedDeviceList().unpairNotices, [])
            _ = try await peer.poll()
            XCTAssertNil(try peer.store.loadPairedDeviceList().device(remover.id), "remover is Mac: \(removerIsMac)")
            h.clock.advance(by: 31)
            let notices = h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }
            await XCTAssertEqualAsync(try await remover.pass().notices.events, [])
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
        await XCTAssertEqualAsync(try await phone.pass().notices.events, [], "nothing goes out while traffic is closed")
        // A new process knows nothing of the removal but the kept notice.
        phone.restart()
        let report = try await phone.pass().notices
        XCTAssertEqual(report.events, [.sent])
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
        await XCTAssertEqualAsync(try await mac.pass().notices.events, [.sent])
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
        await XCTAssertEqualAsync(try await phone.pass().notices.events, [.abandoned(.expired)])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices, [])
        XCTAssertEqual(h.transport.sentEnvelopes.count, sent)
    }

    /// Review round 1: a clock set back after the removal must not stretch the sealed lifetime past 30 days,
    /// which the peer would refuse as too long while the remover forgets the notice as sent.
    func testAClockSetBackKeepsTheRetriedNoticeWithinItsLifetime() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: -3_600)
        phone.restart()
        await XCTAssertEqualAsync(try await phone.pass().notices.events, [.sent])
        let notice = try XCTUnwrap(h.transport.lastSent(.unpairNotice, from: phone.id))
        XCTAssertLessThanOrEqual(notice.expiresAt.timeIntervalSince(notice.sentAt), MessageKind.unpairNoticeLifetime)
        let report = try await mac.poll()
        XCTAssertEqual(report.refusals, [])
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    /// Review round 1: an inbox whose fetch keeps failing does not hold back the kept notice.
    func testAKeptNoticeGoesOutWhenTheInboxFetchFails() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: 31)
        h.transport.failNextZoneFetches(with: [.serviceUnavailable])
        do {
            _ = try await phone.messenger.poll()
            XCTFail("the zone fetch was to fail")
        } catch DeviceTransportError.serviceUnavailable {}
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.sent])
        _ = try await mac.poll()
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    /// Review round 1: a pass that read two kept notices sends neither once a new pairing with its device
    /// dropped it, also when the new pairing lands while that notice waits for submission.
    func testANoticeANewPairingDroppedIsNotSentByAPassThatReadItEarlier() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS), first = try h.makeDevice(.iOS), second = try h.makeDevice(.iOS)
        try await h.pair(mac, first)
        h.clock.advance(by: 11 * 60)
        try await h.pair(mac, second)
        h.clock.advance(by: 11 * 60)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await mac.messenger.removeDevice(first.id)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await mac.messenger.removeDevice(second.id)
        XCTAssertEqual(try mac.store.loadPairedDeviceList().unpairNotices.map(\.deviceID), [first.id, second.id])
        h.clock.advance(by: 31)
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { envelope in
            if envelope.kind == Int64(MessageKind.unpairNotice.rawValue), envelope.recipient == second.id.text { await gate.wait() }
        }
        let messenger = mac.messenger
        let pass = Task { await messenger.sendOwedUnpairNotices() }
        try await gate.waitForArrivals(1)
        var list = try mac.store.loadPairedDeviceList()
        let newPair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 86, count: 16)))
        try list.apply(.add(PairedDevice(card: second.card, pairingID: newPair, displayName: "Phone", pairedAt: h.clock.now())))
        try mac.store.savePairedDeviceList(list)
        gate.open()
        let report = await pass.value
        XCTAssertEqual(report.events, [.sent, .abandoned(.superseded)])
        XCTAssertEqual(h.transport.records(in: second.id).filter { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }, [])
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(second.id)?.pairingID, newPair)
    }

    /// Review round 1: eight notices are kept at most. Expired ones give way first; an unexpired one that has
    /// to give way is reported by the next pass.
    func testANinthNoticeFirstReplacesAnExpiredOneAndReportsADisplacedOne() async throws {
        for allUnexpired in [false, true] {
            let h = DeviceHarness()
            let mac = try h.makeDevice(.macOS)
            var removed: [SimulatedDevice] = []
            for _ in 0..<8 { removed.append(try h.makeDevice(.iOS)) }
            let last = try h.makeDevice(.iOS)
            let now = h.clock.now()
            var list = try PairedDeviceList(devices: [PairedDevice(card: last.card, pairingID: pair, displayName: "Phone", pairedAt: now)])
            list.unpairNotices = removed.enumerated().map { index, device in
                let expiry = index == 0 && !allUnexpired ? now : now.addingTimeInterval(TimeInterval(86_400 + index))
                return PendingUnpairNotice(card: device.card, pairingID: PairingID(rawValue: Data(repeating: UInt8(index), count: 16))!,
                                           expiresAt: UnixTime.date(UnixTime.seconds(expiry)))
            }
            try mac.store.savePairedDeviceList(list)
            h.transport.failNextSends(with: [.networkUnavailable])
            await XCTAssertEqualAsync(try await mac.messenger.removeDevice(last.id), .deferred(.sendFailed))
            let kept = try mac.store.loadPairedDeviceList().unpairNotices.map(\.deviceID)
            XCTAssertEqual(kept, removed.dropFirst().map(\.id) + [last.id], "all unexpired: \(allUnexpired)")
            let pass = await mac.messenger.sendOwedUnpairNotices()
            XCTAssertEqual(pass.events.filter { $0 == .abandoned(.displaced) }.count, allUnexpired ? 1 : 0)
        }
    }

    /// Review round 2: a notice whose sealed deadline passes while it waits for submission is not saved,
    /// and is reported and forgotten as expired.
    func testANoticeWhoseDeadlinePassesBeforeSubmissionIsReportedExpired() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: 30 * 86_400 - 2)
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.unpairNotice.rawValue) { await gate.wait() } }
        let messenger = phone.messenger
        let pass = Task { await messenger.sendOwedUnpairNotices() }
        try await gate.waitForArrivals(1)
        h.clock.advance(by: 3)
        gate.open()
        let report = await pass.value
        XCTAssertEqual(report.events, [.abandoned(.expired)])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices, [])
        XCTAssertEqual(h.transport.records(in: mac.id).filter { $0.kind == Int64(MessageKind.unpairNotice.rawValue) }, [])
    }

    /// Review round 2: a list that cannot be read defers the notice; only a read that shows it gone drops it.
    func testAListReadFailureDefersTheNoticeInsteadOfDroppingIt() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: 31)
        let loads = LoadCounter()
        phone.store.beforeLoad = { if loads.next() == 2 { throw CocoaError(.fileReadUnknown) } }
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.deferred(.storageUnavailable)])
        phone.store.beforeLoad = nil
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices.count, 1)
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.sent])
        _ = try await mac.poll()
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    /// Review round 2: a sent notice is forgotten only under a permit of the epoch that sent it, so nothing
    /// is written once traffic closed; the kept notice goes out again later, which the peer refuses harmlessly.
    func testASentNoticeIsNotForgottenAfterTrafficClosed() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: 31)
        let access = phone.messenger.upgradeAccess
        h.transport.afterSubmission = { if $0.kind == Int64(MessageKind.unpairNotice.rawValue) { access.setAvailable(false) } }
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.sent])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices.count, 1, "no write after traffic closed")
        h.transport.afterSubmission = nil
        access.setAvailable(true)
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.sent])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices, [])
        _ = try await mac.poll()
        XCTAssertNil(try mac.store.loadPairedDeviceList().device(phone.id))
    }

    /// Review round 3: a CloudKit retry-after reaching past the notice's lifetime holds only a live notice;
    /// the first pass after expiry forgets it.
    func testARetryAfterPastTheLifetimeStillLetsTheNoticeExpire() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        h.transport.failNextSends(with: [.rateLimited(retryAfter: 40 * 86_400)])
        await XCTAssertEqualAsync(try await phone.messenger.removeDevice(mac.id), .deferred(.sendFailed))
        h.clock.advance(by: 30 * 86_400)
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.abandoned(.expired)])
        XCTAssertEqual(try phone.store.loadPairedDeviceList().unpairNotices, [])
    }

    /// Review round 4: a failed first read of the list is reported once for the pass while notices may be
    /// kept, and not at all once a read showed none.
    func testAFailedFirstListReadIsReportedWhileNoticesMayBeKept() async throws {
        let h = DeviceHarness()
        let (mac, phone) = try await upgradedPair(h)
        let failing: @Sendable () throws -> Void = { throw CocoaError(.fileReadUnknown) }
        _ = await phone.messenger.sendOwedUnpairNotices()
        phone.store.beforeLoad = failing
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [], "a read showed no notice")
        phone.store.beforeLoad = nil
        h.transport.failNextSends(with: [.networkUnavailable])
        _ = try await phone.messenger.removeDevice(mac.id)
        h.clock.advance(by: 31)
        phone.store.beforeLoad = failing
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.deferred(.storageUnavailable)])
        phone.store.beforeLoad = nil
        await XCTAssertEqualAsync(await phone.messenger.sendOwedUnpairNotices().events, [.sent])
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

/// Counts calls across tasks.
private final class LoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int { lock.withLock { count += 1; return count } }
}
