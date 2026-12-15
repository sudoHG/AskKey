@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// The commit–reveal rules the enrollment session applies (ADR 0015, as used by the credential-sync
/// spec → Enrollment pairing), checked against the messages on the wire rather than between the
/// two simulated Macs, plus the publication order and the challenge deadline.
final class SyncEnrollmentProtocolTests: XCTestCase {
    func testTheTranscriptAndBothCodesComeFromTheLinkTheCardsAndTheRevealedSecret() async throws {
        let pair = try await SyncEnrollmentPair()
        let code1 = try await pair.exchangeToCodes()
        let psk = pair.link.pairing.preSharedKey
        let transport = pair.harness.transport
        let request = try PairingRuleTests.open(try XCTUnwrap(transport.lastSent(.pairingRequest, from: pair.joiner.id)),
                                                with: pair.member, preSharedKey: psk)
        let requestPayload = try PairingRequestPayload(decoding: request.payload)
        XCTAssertEqual(requestPayload.card, pair.joiner.card, "the request carries the joining Mac's card")
        XCTAssertEqual(requestPayload.displayName, "Desk Mac")
        let challenge = try PairingRuleTests.open(try XCTUnwrap(transport.lastSent(.pairingChallenge, from: pair.member.id)),
                                                  with: pair.joiner, preSharedKey: psk)
        let challengePayload = try PairingChallengePayload(decoding: challenge.payload)
        XCTAssertEqual(challengePayload.card, pair.member.card, "the challenge carries the member's card")
        XCTAssertEqual(challengePayload.displayName, "Studio Mac")
        XCTAssertEqual(challengePayload.requestDigest, request.digest)
        let reveal = try PairingRevealPayload(decoding: PairingRuleTests.open(
            try XCTUnwrap(transport.lastSent(.pairingReveal, from: pair.joiner.id)), with: pair.member, preSharedKey: psk).payload)
        XCTAssertEqual(reveal.challengeDigest, challenge.digest)
        XCTAssertEqual(PairingDerivation.commitment(sessionID: pair.link.sessionID, secret: reveal.secret), requestPayload.commitment)

        // `T` covers all 122 bytes of the link, the joiner's card first, as the spec orders it.
        let transcript = SyncEnrollmentDerivation.transcript(link: pair.link.bytes, joinerCard: requestPayload.card.bytes,
                                                             commitment: requestPayload.commitment,
                                                             memberCard: challengePayload.card.bytes, nonce: challengePayload.nonce,
                                                             joinerSecret: reveal.secret)
        let secret = pair.link.pairing.secret
        XCTAssertEqual(code1, SyncEnrollmentDerivation.joinerCode(qrSecret: secret, transcript: transcript))
        let code2 = try await pair.consentAndShowCode2(code1: code1)
        XCTAssertEqual(code2, SyncEnrollmentDerivation.memberCode(qrSecret: secret, transcript: transcript))
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        XCTAssertEqual(joined.transcript, transcript)
        XCTAssertEqual(joined.enrollmentTag, SyncEnrollmentDerivation.enrollmentTag(transcript: transcript))
        XCTAssertEqual(joined.confirmation.transcript, transcript)
    }

    func testALinkWithAnotherLibraryIDLeadsToACode1TheMemberRefuses() async throws {
        // Same session, QR secret and member card: only the library ID differs, so the request,
        // challenge and reveal all pass, but the two Macs hash different links into `T`.
        let pair = try await SyncEnrollmentPair()
        let tampered = SyncEnrollmentLink(pairing: pair.link.pairing, libraryID: SyncTestData.id("other library"))
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: tampered.text, displayName: "Desk Mac")
        try await pair.member.poll()
        try await pair.joiner.poll()
        try await pair.member.poll()
        let code1 = try await XCTUnwrapAsync(await pair.joiner.shownJoinerCode())
        let joinerPeer = PairingPeer(deviceID: pair.joiner.id, platform: .macOS, displayName: "Desk Mac")
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .enteringJoinerCode(peer: joinerPeer, attemptsRemaining: 3))
        await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode(code1.formatted),
                                   DeviceMessengerError.wrongCode(attemptsRemaining: 2))
    }

    func testASecondVerifiedRequestEndsTheMembersSession() async throws {
        let pair = try await SyncEnrollmentPair()
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        try await pair.member.poll()
        let other = try pair.harness.makeDevice(.macOS)
        try await other.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Other Mac")
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.secondRequest))
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.cancelledByPeer), "the frozen joining Mac is told")
    }

    func testAVerifiedChallengeWithOtherBytesEndsTheJoiningMacsSession() async throws {
        let pair = try await SyncEnrollmentPair()
        _ = try await pair.exchangeToCodes()
        // The member's key signs a second challenge with another nonce for the same request.
        let request = try PairingRuleTests.open(try XCTUnwrap(pair.harness.transport.lastSent(.pairingRequest, from: pair.joiner.id)),
                                                with: pair.member, preSharedKey: pair.link.pairing.preSharedKey)
        let second = PairingChallengePayload(sessionID: pair.link.sessionID, requestDigest: request.digest, card: pair.member.card,
                                             nonce: RandomBytes.make(32), displayName: "Studio Mac")
        pair.harness.transport.insert(try PairingRuleTests.seal(.pairingChallenge, second.encoded, from: pair.member, to: pair.joiner,
                                                                harness: pair.harness), intoInboxOf: pair.joiner.id)
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.conflictingChallenge))
        XCTAssertNotNil(pair.harness.transport.lastSent(.pairingCancellation, from: pair.joiner.id), "a signed cancellation")
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.cancelledByPeer))
    }

    func testARevealThatDoesNotMatchTheCommitmentEndsTheMembersSession() async throws {
        let pair = try await SyncEnrollmentPair()
        pair.harness.transport.dropping(.pairingReveal, from: pair.joiner.id)
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        try await pair.member.poll()
        try await pair.joiner.poll()
        pair.harness.transport.interceptor = nil
        let challenge = try PairingRuleTests.open(try XCTUnwrap(pair.harness.transport.lastSent(.pairingChallenge, from: pair.member.id)),
                                                  with: pair.joiner, preSharedKey: pair.link.pairing.preSharedKey)
        let forged = PairingRevealPayload(sessionID: pair.link.sessionID, challengeDigest: challenge.digest, secret: RandomBytes.make(32))
        pair.harness.transport.insert(try PairingRuleTests.seal(.pairingReveal, forged.encoded, from: pair.joiner, to: pair.member,
                                                                harness: pair.harness), intoInboxOf: pair.member.id)
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.commitmentMismatch))
        XCTAssertNotNil(pair.harness.transport.lastSent(.pairingCancellation, from: pair.member.id), "a signed cancellation")
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.cancelledByPeer))
    }

    func testAFirstChallengeProcessedAfterSixtySecondsWithdrawsTheRequest() async throws {
        let pair = try await SyncEnrollmentPair()
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        try await pair.member.poll()
        pair.harness.clock.advance(by: 59)
        await pair.joiner.messenger.advanceSyncEnrollmentTimers()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .waitingForChallenge)
        // The poll's timers run at 59 seconds; its fetch returns the challenge at 61.
        let clock = pair.harness.clock
        pair.harness.transport.onZoneFetch = { clock.advance(by: 2) }
        try await pair.joiner.poll()
        pair.harness.transport.onZoneFetch = nil
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.noChallenge))
        XCTAssertNil(pair.harness.transport.lastSent(.pairingReveal, from: pair.joiner.id), "no secret is revealed")
        XCTAssertNotNil(pair.harness.transport.lastSent(.pairingWithdrawal, from: pair.joiner.id))
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.cancelledByPeer))
    }

    func testTheLinkAppearsOnlyAfterItsPublicationIsSavedAndACancelDuringTheSaveLeavesNoRecord() async throws {
        let harness = DeviceHarness()
        let member = try harness.makeDevice(.macOS)
        let messenger = member.messenger
        let observed = ObservedPhases()
        harness.transport.beforeSubmission = { envelope in
            guard envelope.kind == Int64(MessageKind.cardPublication.rawValue) else { return }
            observed.append(await messenger.syncEnrollmentPhase)
        }
        let link = try await messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac")
        XCTAssertEqual(observed.phases, [nil], "no link is shown while its publication is being saved")
        await XCTAssertEqualAsync(await member.syncPhase(), .showingLink(link))

        harness.transport.beforeSubmission = { envelope in
            guard envelope.kind == Int64(MessageKind.cardPublication.rawValue) else { return }
            await messenger.cancelSyncEnrollment()
        }
        await XCTAssertThrowsAsync(try await messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac"),
                                   DeviceMessengerError.sessionEnded)
        harness.transport.beforeSubmission = nil
        XCTAssertFalse(harness.transport.records(in: member.id).contains { $0.kind == Int64(MessageKind.cardPublication.rawValue) },
                       "the publication saved after the cancel, and the earlier one, are deleted")
        await XCTAssertNilAsync(await member.syncPhase())
    }
}

/// Phases read from inside a transport hook.
private final class ObservedPhases: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SyncEnrollmentPhase?] = []

    var phases: [SyncEnrollmentPhase?] { lock.withLock { values } }
    func append(_ phase: SyncEnrollmentPhase?) { lock.withLock { values.append(phase) } }
}
