@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Routing and refusal rules around enrollment pairing: which Mac takes kind 2, Mac-only cards,
/// each flow refusing the other's link, and a phone pairing running beside an enrollment.
final class SyncEnrollmentRuleTests: XCTestCase {
    func testOnlyAnEnrollmentsJoiningMacTakesKind2OnAMac() async throws {
        XCTAssertFalse(MessageKind.pairingChallenge.canBeReceived(on: .macOS))
        XCTAssertTrue(MessageKind.pairingChallenge.canBeReceived(on: .macOS, asSyncResponder: true))
        XCTAssertTrue(MessageKind.pairingChallenge.canBeReceived(on: .iOS))
        for kind in MessageKind.allCases where kind != .pairingChallenge {
            for platform in [DevicePlatform.macOS, .iOS] {
                XCTAssertEqual(kind.canBeReceived(on: platform, asSyncResponder: true), kind.canBeReceived(on: platform), "\(kind)")
            }
        }

        // Once the joining Mac's session ended, the same challenge is refused before it is opened.
        let pair = try await SyncEnrollmentPair()
        _ = try await pair.exchangeToCodes()
        let challenge = try XCTUnwrap(pair.harness.transport.lastSent(.pairingChallenge, from: pair.member.id))
        await pair.joiner.messenger.cancelSyncEnrollment()
        pair.harness.transport.insert(challenge, intoInboxOf: pair.joiner.id)
        let report = try await pair.joiner.poll()
        XCTAssertEqual(report.refusals, [.noSession])
    }

    func testTheMemberRefusesARequestFromAnIPhoneCard() async throws {
        let pair = try await SyncEnrollmentPair()
        let phone = try pair.harness.makeDevice(.iOS)
        let sessionID = pair.link.sessionID
        let payload = PairingRequestPayload(sessionID: sessionID, card: phone.card,
                                            commitment: PairingDerivation.commitment(sessionID: sessionID, secret: Data(count: 32)),
                                            displayName: "Pocket Phone")
        let now = UnixTime.seconds(pair.harness.clock.now())
        let sealed = try MessageCodec.seal(kind: .pairingRequest, payload: payload.encoded, identity: phone.identity, to: pair.member.card,
                                           scope: sessionID.rawValue, preSharedKey: pair.link.pairing.preSharedKey,
                                           sentAt: now, expiresAt: now + 600)
        pair.harness.transport.insert(sealed.envelope, intoInboxOf: pair.member.id)
        let report = try await pair.member.poll()
        XCTAssertEqual(report.refusals, [.routingMismatch])
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .showingLink(pair.link), "no request was frozen")
    }

    func testEachFlowRefusesTheOthersLinkAndAnIPhoneCannotEnroll() async throws {
        let pair = try await SyncEnrollmentPair()
        let phone = try pair.harness.makeDevice(.iOS)
        await XCTAssertThrowsAsync(try await phone.messenger.joinPairing(scannedText: pair.link.text, displayName: "Pocket Phone"),
                                   PairingQRPayloadError.malformed)
        await XCTAssertThrowsAsync(try await phone.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Pocket Phone"),
                                   DeviceMessengerError.wrongRole)
        await XCTAssertThrowsAsync(try await phone.messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Pocket Phone"),
                                   DeviceMessengerError.wrongRole)
        let phoneQR = try await pair.member.startPairing(displayName: "Studio Mac")
        await XCTAssertThrowsAsync(try await pair.joiner.messenger.joinSyncEnrollment(linkText: phoneQR.text, displayName: "Desk Mac"),
                                   PairingQRPayloadError.malformed)
        // A Mac that answers its own link meets its own keys.
        XCTAssertThrowsError(try SyncEnrollmentSession.respond(to: pair.link, publishedCard: pair.member.card, identity: pair.member.identity,
                                                               card: pair.member.card, displayName: "Studio Mac",
                                                               now: pair.harness.clock.now(), list: PairedDeviceList())) {
            XCTAssertEqual($0 as? DeviceMessengerError, .keyConflict)
        }
    }

    func testAPhonePairingAndAnEnrollmentRunSideBySide() async throws {
        let pair = try await SyncEnrollmentPair()
        let phone = try pair.harness.makeDevice(.iOS)
        let qr = try await pair.member.startPairing(displayName: "Studio Mac")
        XCTAssertTrue(pair.harness.transport.records(in: pair.member.id).contains { $0.recordName == pair.link.sessionID.description },
                      "the phone pairing's cleanup keeps the live enrollment's card publication")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        // The member's polls open each request, challenge and reveal with its own session's secret.
        let code1 = try await pair.exchangeToCodes()
        try await phone.poll()
        try await pair.member.poll()
        let phoneCode = try await XCTUnwrapAsync(await phone.code())
        try await pair.member.messenger.enterPairingCode(phoneCode.formatted)
        try await pair.member.messenger.confirmPairing(approvalReason: "Pair with Pocket Phone")
        try await phone.messenger.confirmPairing(approvalReason: "Pair with Studio Mac")
        try await pair.member.poll()
        try await phone.poll()
        guard case .paired = await pair.member.phase() else { return XCTFail("the phone pairing completes") }

        let code2 = try await pair.consentAndShowCode2(code1: code1)
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        try await pair.joiner.messenger.submitSyncEnrollmentConfirmation(try XCTUnwrap(joined.sealedConfirmation))
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncResult()?.transcript, joined.transcript)
        await XCTAssertEqualAsync(try await pair.member.devices().map(\.deviceID), [phone.id], "only the phone is on the list")
        await XCTAssertEqualAsync(try await pair.joiner.devices().count, 0)
    }
}
