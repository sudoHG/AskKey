@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class PairingRuleTests: XCTestCase {
    func testQRPublicationCannotSubmitOrReturnAfterAccountChange() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS)
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { _ in await gate.wait() }
        let pairing = Task { try await mac.messenger.startPairing(displayName: "Mac") }
        try await gate.waitForArrivals(1)
        mac.messenger.upgradeAccess.invalidateAccount()
        gate.open()
        await XCTAssertThrowsErrorAsync(try await pairing.value)
        XCTAssertTrue(h.transport.records(in: mac.id).isEmpty)
        let phase = await mac.messenger.pairingPhase
        XCTAssertNil(phase)
    }

    func testPublicationCleanupKeepsTheRecordWhenItsAccountIsInvalidatedAtSubmission() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS)
        let qr = try await mac.startPairing(displayName: "Mac")
        let access = mac.messenger.upgradeAccess
        h.transport.beforeDeletion = { access.setAvailable(false) }
        await mac.messenger.cancelPairing()
        XCTAssertEqual(h.transport.records(in: mac.id).map(\.recordName), [qr.sessionID.description])
        h.transport.beforeDeletion = nil
        access.setAvailable(true)
        try await mac.messenger.advanceTimers()
        XCTAssertTrue(h.transport.records(in: mac.id).isEmpty)
    }

    func testScanCannotUseAnAccountInvalidatedDuringLookupOrRequestSubmission() async throws {
        for invalidateAtLookup in [true, false] {
            let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
            let qr = try await mac.startPairing(displayName: "Mac")
            let access = phone.messenger.upgradeAccess
            let switchAccount: @Sendable () -> Void = {
                access.setAvailable(false)
                access.setAvailable(true)
            }
            if invalidateAtLookup { h.transport.onNamedFetch = switchAccount }
            else { h.transport.beforeSubmission = { _ in switchAccount() } }
            await XCTAssertThrowsErrorAsync(try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Phone")) {
                XCTAssertEqual($0 as? DeviceMessageRefusal, .bindingMismatch)
            }
            h.transport.beforeSubmission = nil
            try await phone.messenger.advanceTimers()
            XCTAssertNil(h.transport.lastSent(.pairingRequest, from: phone.id))
        }
    }

    func testResponderGetsSixtySecondsForAChallengeAfterASlowPublicationFetch() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        harness.transport.dropping(.pairingChallenge)
        harness.transport.onNamedFetch = { [clock = harness.clock] in clock.advance(by: 65) }
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        let request = try XCTUnwrap(harness.transport.lastSent(.pairingRequest, from: phone.id))
        XCTAssertEqual(request.sentAt, harness.clock.now())
        try await mac.poll()
        harness.clock.advance(by: 59)
        try await phone.messenger.advanceTimers()
        await XCTAssertEqualAsync(await phone.phase(), .waitingForChallenge)
        harness.clock.advance(by: 1)
        try await phone.messenger.advanceTimers()
        await XCTAssertEqualAsync(await phone.phase()?.endReason, .noChallenge)
        let withdrawal = try XCTUnwrap(harness.transport.lastSent(.pairingWithdrawal, from: phone.id))
        XCTAssertEqual(withdrawal.recordType, .quiet)
        try await mac.poll()
        await XCTAssertEqualAsync(await mac.phase()?.endReason, .cancelledByPeer)
        let macDevices = try await mac.devices()
        XCTAssertTrue(macDevices.isEmpty)
    }

    func testConfirmationWithTheWrongRoleOrSignerIsRefused() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        try await mac.poll()
        try await phone.poll()
        harness.transport.dropping(.pairingConfirmation, from: phone.id)
        try await phone.confirm()
        let genuine = try XCTUnwrap(harness.transport.lastSent(.pairingConfirmation, from: phone.id))
        let transcriptHash = try Self.open(genuine, with: mac).payload.subdata(in: 17..<49)

        let valid = try Self.open(genuine, with: mac).payload
        for offset in [0, 64] {
            var damaged = valid
            damaged[damaged.count - HybridSignature.byteCount + offset] ^= 1
            harness.transport.insert(try Self.seal(.pairingConfirmation, damaged, from: phone, to: mac, harness: harness),
                                     intoInboxOf: mac.id)
            let report = try await mac.poll()
            XCTAssertEqual(report.refusals, [.bindingMismatch])
            XCTAssertTrue(try mac.store.loadPairedDeviceList().devices.isEmpty)
        }
        let stranger = SoftwareDeviceIdentity()
        for (role, signer) in [(PairingRole.initiator, phone.id), (.responder, mac.id),
                               (.responder, DeviceID(messagePublicKey: stranger.messagePublicKey))] {
            let signature = try await phone.identity.signWithApprovalKey(
                PairingConfirmationPayload.signedBytes(role: role, signer: signer, transcriptHash: transcriptHash),
                reason: "test")
            let payload = PairingConfirmationPayload.encode(role: role, signer: signer, transcriptHash: transcriptHash,
                                                            signature: signature)
            harness.transport.insert(try Self.seal(.pairingConfirmation, payload, from: phone, to: mac, harness: harness),
                                     intoInboxOf: mac.id)
            let report = try await mac.poll()
            XCTAssertEqual(report.refusals, [.bindingMismatch], "\(role) \(signer)")
        }
        // A confirmation whose approval signature is by the message key is refused too.
        let fields = PairingConfirmationPayload.fields(role: .responder, signer: phone.id, transcriptHash: transcriptHash)
        let wrongKey = try phone.identity.signWithMessageKey(DomainLabel.pairingConfirmation + fields)
        harness.transport.insert(try Self.seal(.pairingConfirmation, fields + wrongKey, from: phone, to: mac, harness: harness),
                                 intoInboxOf: mac.id)
        await XCTAssertEqualAsync(try await mac.poll().refusals, [.bindingMismatch])

        try await mac.confirm()
        guard case .waitingForPeer = await mac.phase() else { return XCTFail("no valid confirmation from the phone yet") }
        harness.transport.insert(genuine, intoInboxOf: mac.id)
        try await mac.poll()
        guard case .paired = await mac.phase() else { return XCTFail("the genuine confirmation completes the pairing") }
    }

    func testRequestFirstFetchedMoreThanThirtySecondsAfterTheQRExpiryIsNotFrozen() async throws {
        for (delay, frozen) in [(29.0, true), (31.0, false)] {
            let harness = DeviceHarness()
            let mac = try harness.makeDevice(.macOS)
            let phone = try harness.makeDevice(.iOS)
            let qr = try await mac.startPairing(displayName: "Studio Mac")
            harness.clock.advance(by: PairingSession.qrLifetime - 10)
            try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
            harness.clock.advance(by: 10 + delay)
            let report = try await mac.poll()
            if frozen {
                await XCTAssertNotNilAsync(await mac.frozenPeer(), "fetched \(delay) s after the QR expiry")
            } else {
                XCTAssertEqual(report.refusals, [.requestTooLate])
                guard case .showingQRCode = await mac.phase() else { return XCTFail("nothing frozen") }
            }
        }
    }

    func testChallengeThatFailsToSendIsResentWithTheSameMessageID() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        harness.transport.failNextSends(with: [.networkUnavailable, .networkUnavailable])
        let first = try await mac.poll()
        XCTAssertEqual(first.processed, 1, "frozen; the challenge waits in the outbox")
        XCTAssertNil(harness.transport.records(in: phone.id).first)
        harness.clock.advance(by: 5)
        try await mac.poll()
        XCTAssertEqual(harness.transport.records(in: phone.id).count, 1, "the challenge is resent")
        let attempts = harness.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.pairingChallenge.rawValue) }
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(Set(attempts.map(\.recordName)).count, 1)
        try await phone.poll()
        await XCTAssertNotNilAsync(await phone.code())
    }

    func testNinthPairingIsRefused() async throws {
        let harness = DeviceHarness()
        let full = try PairedDeviceList(devices: (0..<8).map { _ in try Self.syntheticEntry(harness) })
        let mac = try harness.makeDevice(.macOS, list: full)
        let phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Ninth Phone")
        try await mac.poll()
        await XCTAssertEqualAsync(await mac.phase()?.endReason, .deviceLimitReached)
        try await phone.poll()
        await XCTAssertEqualAsync(await phone.phase()?.endReason, .cancelledByPeer)
        let macDevices = try await mac.devices()
        let phoneDevices = try await phone.devices()
        XCTAssertEqual(macDevices.count, 8)
        XCTAssertTrue(phoneDevices.isEmpty)

        let fullPhone = try harness.makeDevice(.iOS, list: full)
        let other = try harness.makeDevice(.macOS)
        let otherQR = try await other.messenger.startPairing(displayName: "Other Mac")
        do {
            try await fullPhone.messenger.joinPairing(scannedText: otherQR.text, displayName: "Full Phone")
            XCTFail("a responder with 8 devices refuses a ninth")
        } catch DeviceMessengerError.deviceLimitReached {}
    }

    func testPairingAgainReplacesTheEntryAndPairingID() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        let first = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        harness.clock.advance(by: 11 * 60)
        try await harness.pair(mac, phone)
        let second = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        let macDevices = try await mac.devices()
        XCTAssertEqual(macDevices.count, 1)
        XCTAssertNotEqual(first.pairingID, second.pairingID)
        await XCTAssertEqualAsync(try await phone.entry(for: mac)?.pairingID, second.pairingID)
    }

    func testCardThatReusesThisDevicesKeyIsRefused() async throws {
        let harness = DeviceHarness()
        let macMessageKey = P256.Signing.PrivateKey()
        let macApprovalKey = P256.Signing.PrivateKey()
        let mac = try harness.makeDevice(.macOS, identity: SoftwareDeviceIdentity(
            messageKey: macMessageKey, agreementKey: P256.KeyAgreement.PrivateKey(), approvalKey: macApprovalKey))
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        // The Mac refuses a card that reuses its approval key, which the QR code does not show.
        let copycat = try harness.makeDevice(.iOS, identity: SoftwareDeviceIdentity(
            messageKey: P256.Signing.PrivateKey(), agreementKey: P256.KeyAgreement.PrivateKey(), approvalKey: macApprovalKey))
        await XCTAssertThrowsErrorAsync(try await copycat.messenger.joinPairing(scannedText: qr.text, displayName: "Copycat"))
        await XCTAssertEqualAsync(try await mac.poll().processed, 0)
        guard case .showingQRCode = await mac.phase() else { return XCTFail("nothing frozen") }
        // A responder refuses a code whose keys are its own.
        let mirror = try harness.makeDevice(.iOS, identity: SoftwareDeviceIdentity(
            messageKey: P256.Signing.PrivateKey(), agreementKey: P256.KeyAgreement.PrivateKey(), approvalKey: macMessageKey))
        do {
            try await mirror.messenger.joinPairing(scannedText: qr.text, displayName: "Mirror")
            XCTFail("the code's keys equal the responder's own")
        } catch DeviceMessengerError.keyConflict {}

        do {
            try await mac.messenger.joinPairing(scannedText: qr.text, displayName: "Itself")
            XCTFail("a device cannot answer its own code")
        } catch DeviceMessengerError.wrongRole {}
    }

    func testUnusableIdentityEndsTheSession() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        let phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        try await mac.poll()
        try await phone.poll()
        phone.identity.isUnusable = true
        do {
            try await phone.confirm()
            XCTFail("an unusable approval key throws")
        } catch DeviceIdentityError.unusable {}
        await XCTAssertEqualAsync(await phone.phase()?.endReason, .identityUnusable)
        await mac.messenger.cancelPairing()
        let report = try await phone.poll()
        XCTAssertEqual(report.processed, 0)
        XCTAssertTrue(try phone.store.loadPairedDeviceList().devices.isEmpty)
    }

    // MARK: Helpers

    static func syntheticEntry(_ harness: DeviceHarness) throws -> PairedDevice {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        let card = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .iOS, createdAt: harness.clock.now())
        return PairedDevice(card: card, pairingID: PairingID(rawValue: RandomBytes.make(16))!, displayName: "Synthetic",
                            pairedAt: harness.clock.now())
    }

    /// Opens an envelope with the recipient's keys, as only the recipient can.
    static func open(_ envelope: DeviceEnvelope, with recipient: SimulatedDevice,
                     preSharedKey: HPKEPreSharedKey? = nil) throws -> InnerMessage {
        let now = Date(timeIntervalSince1970: TimeInterval(UnixTime.exactSeconds(envelope.sentAt)!))
        let routing = try MessageCodec.routing(of: envelope, ownID: recipient.id, now: now)
        let salt = routing.kind.isPairing ? preSharedKey ?? recipient.pairingSalt : nil
        let scope = try XCTUnwrap(salt?.identifier ?? recipient.store.loadPairedDeviceList().device(routing.sender)?.pairingID.rawValue)
        return try MessageCodec.open(envelope, routing: routing, ownID: recipient.id, identity: recipient.identity,
                                     scope: scope, preSharedKey: salt, now: now)
    }

    /// Seals a message signed by `sender`'s real message key.
    static func seal(_ kind: MessageKind, _ payload: Data, from sender: SimulatedDevice, to recipient: SimulatedDevice,
                     harness: DeviceHarness, lifetime: Int64 = 300, sentOffset: Int64 = 0) throws -> DeviceEnvelope {
        let sentAt = UnixTime.seconds(harness.clock.now()) + sentOffset
        return try MessageCodec.seal(kind: kind, payload: payload, identity: sender.identity, to: recipient.card, scope: kind.isPairing ? try XCTUnwrap(recipient.pairingSalt?.identifier) : Data(payload.prefix(16)), preSharedKey: kind.isPairing ? recipient.pairingSalt : nil,
                                     sentAt: sentAt, expiresAt: sentAt + lifetime).envelope
    }
}
