@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class SealedMessageTests: XCTestCase {
    private var harness: DeviceHarness!
    private var mac: SimulatedDevice!
    private var phone: SimulatedDevice!

    override func setUp() async throws {
        harness = DeviceHarness()
        mac = try harness.makeDevice(.macOS)
        phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        harness.clock.advance(by: 11 * 60)
    }

    func testEnvelopeAndBodyFollowTheLayouts() async throws {
        let checkID = try await mac.messenger.sendDeliveryCheck(to: phone.id)
        let envelope = try XCTUnwrap(harness.transport.lastSent(.deliveryCheck, from: mac.id))
        XCTAssertEqual(envelope.recordType, .alert)
        XCTAssertEqual(envelope.recordName, checkID.text)
        XCTAssertEqual(envelope.sender, mac.id.text)
        XCTAssertEqual(envelope.recipient, phone.id.text)
        XCTAssertEqual(envelope.kind, 7)
        XCTAssertEqual(envelope.expiresAt.timeIntervalSince(envelope.sentAt), 600)
        XCTAssertEqual(envelope.body.first, 2)
        XCTAssertEqual(envelope.body[1089], 0x04, "the encapsulated key is an uncompressed point")
        let inner = try PairingRuleTests.open(envelope, with: phone)
        XCTAssertEqual(inner.bytes.count, 70 + 16 + 3373, "header, the pairing ID, the signature")
        XCTAssertEqual(inner.bytes.first, 2)
        XCTAssertEqual(inner.bytes[1], 7)
        XCTAssertEqual(inner.bytes.subdata(in: 2..<18), mac.id.rawValue)
        XCTAssertEqual(inner.bytes.subdata(in: 18..<34), phone.id.rawValue)
        XCTAssertEqual(inner.bytes.subdata(in: 34..<50), checkID.rawValue)
        XCTAssertEqual(inner.bytes.subdata(in: 66..<70), Data([0, 0, 0, 16]))
        XCTAssertTrue(inner.hasValidSignature(from: mac.card))

        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        let second = try XCTUnwrap(harness.transport.lastSent(.deliveryCheck, from: mac.id))
        XCTAssertNotEqual(second.body.subdata(in: 1..<66), envelope.body.subdata(in: 1..<66),
                          "every message uses a new HPKE context")
        for kind in MessageKind.allCases {
            XCTAssertEqual(kind.recordType, kind == .deliveryCheck || kind == .approvalRequest ? .alert : .quiet)
            XCTAssertEqual(kind.usesPreSharedKey, kind.isPairing)
        }
    }

    func testTamperedOrRedirectedMessagesAreRefusedAndChangeNothing() async throws {
        let cases: [(String, DeviceMessageRefusal, @Sendable (DeviceEnvelope) -> DeviceEnvelope)] = [
            ("ciphertext", .decryptionFailed, { var e = $0; e.body[e.body.count - 1] ^= 1; return e }),
            ("encapsulated key", .malformed, { var e = $0; e.body[1089] = 0x05; return e }),
            ("body version", .malformed, { var e = $0; e.body[0] = 1; return e }),
            ("sent time", .decryptionFailed, { var e = $0; e.sentAt += 1; return e }),
            ("expiry", .decryptionFailed, { var e = $0; e.expiresAt -= 1; return e }),
            ("record name", .decryptionFailed, { var e = $0; e.recordName = MessageID.random().text; return e }),
            ("kind", .decryptionFailed, { var e = $0; e.kind = 8; e.recordType = .quiet; return e }),
            ("record type", .recordTypeMismatch, { var e = $0; e.recordType = .quiet; return e }),
            ("unknown kind", .unknownKind, { var e = $0; e.kind = 14; return e }),
            ("sender", .unknownSender, { var e = $0; e.sender = DeviceID(rawValue: Data(count: 16))!.text; return e }),
            ("non-canonical sender", .malformed, { var e = $0; e.sender = e.sender.uppercased(); return e }),
            ("fractional time", .malformed, { var e = $0; e.sentAt += 0.5; return e }),
        ]
        for (name, refusal, change) in cases {
            harness.transport.interceptor = { _ in .tamper(change) }
            try await mac.messenger.sendDeliveryCheck(to: phone.id)
            let report = try await phone.poll()
            XCTAssertEqual(report.refusals, [refusal], name)
            XCTAssertTrue(harness.transport.records(in: phone.id).isEmpty, "\(name): refused messages are deleted")
            XCTAssertNil(harness.transport.records(in: mac.id).first, "\(name): no reply")
        }
        await XCTAssertFalseAsync(try await XCTUnwrapAsync(try await phone.entry(for: mac)).isReached)
    }

    func testLegacyRemovalAndDecisionCannotBeRewrappedForAnActivePair() async throws {
        let before = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        let sent = UnixTime.seconds(harness.clock.now())
        for kind in [MessageKind.unpairNotice, .approvalDecision] {
            let sealed = try MessageCodec.seal(kind: kind, payload: before.pairingID.rawValue, identity: phone.identity,
                                               to: mac.card, scope: before.pairingID.rawValue, preSharedKey: nil,
                                               sentAt: sent, expiresAt: sent + 60)
            let header = sealed.inner.bytes.prefix(66)
            var legacy = Data(sealed.inner.bytes.dropLast(HybridSignature.byteCount))
            legacy[0] = 1
            let signature = try phone.identity.signWithMessageKey(legacy)
            legacy += signature.prefix(64)
            var old = sealed.envelope
            old.body = Data([1]) + legacy
            var wrapped = sealed.envelope
            wrapped.body = try ApprovalFixture.wrap(legacy, header: header, scope: before.pairingID.rawValue, to: mac)
            for envelope in [old, wrapped] {
                harness.transport.insert(envelope, intoInboxOf: mac.id)
                let report = try await mac.poll()
                XCTAssertEqual(report.refusals, [.malformed])
                XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id), before)
            }
        }
    }

    func testMessageForOneDeviceIsRefusedByAnother() async throws {
        let tablet = try harness.makeDevice(.iOS)
        try await harness.pair(mac, tablet)
        harness.clock.advance(by: 11 * 60)
        harness.transport.dropping(.deliveryCheck)
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        var envelope = try XCTUnwrap(harness.transport.lastSent(.deliveryCheck, from: mac.id))
        harness.transport.insert(envelope, intoInboxOf: tablet.id)
        await XCTAssertEqualAsync(try await tablet.poll().refusals, [.wrongRecipient])
        envelope.recipient = tablet.id.text
        harness.transport.insert(envelope, intoInboxOf: tablet.id)
        await XCTAssertEqualAsync(try await tablet.poll().refusals, [.decryptionFailed])
        await XCTAssertFalseAsync(try await XCTUnwrapAsync(try await tablet.entry(for: mac)).isReached)
    }

    func testExpiredReplayedAndUnknownSenderMessagesAreRefused() async throws {
        harness.transport.delaying(.deliveryCheck)
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        harness.clock.advance(by: 10 * 60)
        harness.transport.releaseDelayed()
        await XCTAssertEqualAsync(try await phone.poll().refusals, [.expired])

        harness.transport.interceptor = { _ in .duplicate }
        try await mac.messenger.sendDeliveryCheck(to: phone.id)
        await XCTAssertEqualAsync(try await phone.poll().processed, 1)
        harness.transport.releaseDelayed()
        await XCTAssertEqualAsync(try await phone.poll().refusals, [.replayed])
        harness.transport.interceptor = nil

        let stranger = try harness.makeDevice(.iOS)
        harness.transport.insert(try PairingRuleTests.seal(.deliveryCheck, PairingIDPayload(pairingID: PairingID(rawValue: Data(count: 16))!).encoded,
                                                           from: stranger, to: phone, harness: harness),
                                 intoInboxOf: phone.id)
        await XCTAssertEqualAsync(try await phone.poll().refusals, [.unknownSender])
    }

    func testTimeRulesAndSignaturesAreChecked() async throws {
        let pairingID = try await XCTUnwrapAsync(try await phone.entry(for: mac)).pairingID
        let payload = PairingIDPayload(pairingID: pairingID).encoded
        let future = try PairingRuleTests.seal(.deliveryCheck, payload, from: mac, to: phone, harness: harness, sentOffset: 301)
        let tooLong = try PairingRuleTests.seal(.deliveryCheck, payload, from: mac, to: phone, harness: harness, lifetime: 601)
        let backwards = try PairingRuleTests.seal(.deliveryCheck, payload, from: mac, to: phone, harness: harness,
                                                  lifetime: -1, sentOffset: 100)
        let wrongPairing = try PairingRuleTests.seal(.deliveryCheck, PairingIDPayload(pairingID: PairingID(rawValue: Data(count: 16))!).encoded,
                                                     from: mac, to: phone, harness: harness)
        let trailing = try PairingRuleTests.seal(.deliveryCheck, payload + [0], from: mac, to: phone, harness: harness)
        for (envelope, refusal) in [(future, DeviceMessageRefusal.sentInFuture), (tooLong, .lifetimeTooLong),
                                    (backwards, .lifetimeTooLong), (wrongPairing, .decryptionFailed), (trailing, .malformed)] {
            harness.transport.insert(envelope, intoInboxOf: phone.id)
            await XCTAssertEqualAsync(try await phone.poll().refusals, [refusal])
        }

        // Signed by a key other than the sender's message key.
        let stranger = SoftwareDeviceIdentity()
        let sentAt = UnixTime.seconds(harness.clock.now())
        var writer = ByteWriter()
        writer.append(2)
        writer.append(MessageKind.deliveryCheck.rawValue)
        writer.append(mac.id.rawValue)
        writer.append(phone.id.rawValue)
        let messageID = MessageID.random()
        writer.append(messageID.rawValue)
        writer.appendTime(sentAt)
        writer.appendTime(sentAt + 300)
        writer.appendLengthPrefixed(payload)
        writer.append(try stranger.signWithMessageKey(DomainLabel.message + writer.data))
        let body = try ApprovalFixture.wrap(writer.data, header: writer.data.prefix(66), scope: Data(payload.prefix(16)), to: phone)
        let forged = DeviceEnvelope(recordType: .alert, recordName: messageID.text, sender: mac.id.text,
                                    recipient: phone.id.text, kind: 7, sentAt: UnixTime.date(sentAt),
                                    expiresAt: UnixTime.date(sentAt + 300), body: body)
        harness.transport.insert(forged, intoInboxOf: phone.id)
        await XCTAssertEqualAsync(try await phone.poll().refusals, [.badSignature])
        await XCTAssertFalseAsync(try await XCTUnwrapAsync(try await phone.entry(for: mac)).isReached)
    }

    func testPairingRequestWithoutAnOpenSessionIsRefused() async throws {
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        let other = try harness.makeDevice(.iOS)
        try await other.messenger.joinPairing(scannedText: qr.text, displayName: "Other")
        await mac.messenger.cancelPairing()
        await XCTAssertEqualAsync(try await mac.poll().refusals, [.noSession])
        let report = try await mac.poll()
        XCTAssertEqual(report, InboxReport())
    }
}
