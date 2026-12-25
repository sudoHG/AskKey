@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Enrollment pairing between two simulated Macs (credential-sync spec → Enrollment pairing):
/// software identities, one in-memory transport and one manual clock.
final class SyncEnrollmentTests: XCTestCase {
    /// Whoever asks the person learns what exactly is confirmed, once code 2 has matched, and only the identity that comes
    /// back signs. Without one nothing is signed, and the person may confirm again.
    func testTheConfirmationIsSignedByWhomTheAppNames() async throws {
        struct Declined: Error, Equatable { let request: SyncEnrollmentConfirmationRequest }
        for isOwn in [true, false] {
            let pair = try await SyncEnrollmentPair(), messenger = pair.joiner.messenger
            let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
            await XCTAssertThrowsAsync(try await messenger.confirmSyncEnrollment(approvalReason: "Join") { throw Declined(request: $0) },
                                       DeviceMessengerError.codeRequired)
            try await messenger.enterSyncEnrollmentCode(code2.formatted)
            var declined: Declined?
            do { _ = try await messenger.confirmSyncEnrollment(approvalReason: "Join") { throw Declined(request: $0) } } catch {
                declined = error as? Declined
            }
            let identity: any DeviceIdentity = isOwn ? pair.joiner.identity : SoftwareDeviceIdentity()
            guard isOwn else {
                await XCTAssertThrowsAsync(try await messenger.confirmSyncEnrollment(approvalReason: "Join") { _ in identity },
                                           DeviceIdentityError.unusable)
                continue
            }
            let joined = try await messenger.confirmSyncEnrollment(approvalReason: "Join") { _ in identity }
            XCTAssertEqual(declined?.request, .init(libraryID: SyncTestData.library, joinerID: pair.joiner.id, transcript: joined.transcript))
            XCTAssertEqual(pair.joiner.identity.approvalReasons, ["Join"])
        }
    }

    func testTwoMacsAgreeOnTheResultAfterBothCodesAndNoListEntry() async throws {
        let pair = try await SyncEnrollmentPair()
        let link = pair.link
        XCTAssertEqual(link.text.utf8.count, 194)
        XCTAssertEqual(link.memberID, pair.member.id)
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .showingLink(link))
        // The member's own poll keeps its card publication for the joining Mac.
        try await pair.member.poll()
        XCTAssertTrue(pair.harness.transport.records(in: pair.member.id).contains { $0.recordName == link.sessionID.description })

        try await pair.joiner.messenger.joinSyncEnrollment(linkText: link.text, displayName: "Desk Mac")
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .waitingForChallenge)
        try await pair.member.poll()
        let joinerPeer = PairingPeer(deviceID: pair.joiner.id, platform: .macOS, displayName: "Desk Mac")
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .waitingForJoiner(peer: joinerPeer))
        let report = try await pair.joiner.poll()
        XCTAssertEqual(report.processed, 1, "the joining Mac takes kind 2 while it is a sync responder")
        let memberPeer = PairingPeer(deviceID: pair.member.id, platform: .macOS, displayName: "Studio Mac")
        guard case .showingJoinerCode(let code1, memberPeer, attemptsRemaining: 3) = await pair.joiner.syncPhase() else {
            return XCTFail("the joining Mac shows code 1 once its reveal is sent")
        }
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .enteringJoinerCode(peer: joinerPeer, attemptsRemaining: 3))

        try await pair.member.messenger.enterSyncEnrollmentCode(code1.formatted)
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .consent(peer: joinerPeer), "no code 2 before consent")
        await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode(code1.formatted),
                                        DeviceMessengerError.codeAlreadyAccepted)
        try await pair.member.consent()
        guard case .showingMemberCode(let code2, joinerPeer) = await pair.member.syncPhase() else {
            return XCTFail("the member shows code 2 after consent")
        }
        await XCTAssertThrowsAsync(try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join"),
                                        DeviceMessengerError.codeRequired)
        XCTAssertTrue(pair.joiner.identity.approvalReasons.isEmpty, "no approval-key signature before code 2 matched")
        try await pair.joiner.messenger.enterSyncEnrollmentCode(" \(code2.formatted)\t")
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .memberCodeAccepted(peer: memberPeer))

        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join the synced library")
        XCTAssertEqual(pair.joiner.identity.approvalReasons, ["Join the synced library"])
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .confirmed(joined))
        XCTAssertNil(pair.harness.transport.lastSent(.pairingConfirmation, from: pair.joiner.id), "the caller persists kind 3 first")
        let sealed = try XCTUnwrap(joined.sealedConfirmation)
        XCTAssertEqual(sealed.expiresAt, link.qrExpiry.addingTimeInterval(5 * 60), "resubmittable until the session's original expiry")
        try await pair.joiner.submit(sealed)
        try await pair.member.poll()
        let added = try await XCTUnwrapAsync(await pair.member.syncResult())

        for result in [added, joined] {
            XCTAssertEqual(result.libraryID, SyncTestData.library)
            XCTAssertEqual(result.memberCard, pair.member.card)
            XCTAssertEqual(result.joinerCard, pair.joiner.card)
            XCTAssertEqual(result.memberDisplayName, "Studio Mac")
            XCTAssertEqual(result.joinerDisplayName, "Desk Mac")
            XCTAssertEqual(result.enrollmentTag, SyncEnrollmentDerivation.enrollmentTag(transcript: result.transcript))
            XCTAssertEqual(result.deadline, link.qrExpiry.addingTimeInterval(24 * 60 * 60))
            XCTAssertTrue(result.confirmation.isValid(libraryID: SyncTestData.library, transcript: result.transcript,
                                                      joinerCard: pair.joiner.card))
            XCTAssertTrue(SyncSignature.hasLowS(result.confirmation.signature))
        }
        XCTAssertEqual(added.transcript, joined.transcript)
        XCTAssertEqual(added.confirmation, joined.confirmation)
        XCTAssertNil(added.sealedConfirmation)
        await XCTAssertEqualAsync(try await pair.member.devices().count, 0, "neither Mac adds a paired-device entry")
        await XCTAssertEqualAsync(try await pair.joiner.devices().count, 0)

        // Resubmitting the same record changes nothing, and the card publication is cleaned up.
        try await pair.joiner.submit(sealed)
        let replay = try await pair.member.poll()
        XCTAssertEqual(replay.refusals, [.replayed])
        await XCTAssertEqualAsync(await pair.member.syncResult(), added)
        XCTAssertFalse(pair.harness.transport.records(in: pair.member.id).contains { $0.recordName == link.sessionID.description })
    }

    func testThirdWrongCode1OnTheMemberEndsBothSessions() async throws {
        let pair = try await SyncEnrollmentPair()
        let code1 = try await pair.exchangeToCodes()
        await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode("12 34 5"),
                                        DeviceMessengerError.invalidCodeFormat)
        for remaining in [2, 1, 0] {
            await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode(code1.other),
                                            DeviceMessengerError.wrongCode(attemptsRemaining: remaining))
        }
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.codeMismatch))
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.cancelledByPeer))
    }

    func testThirdWrongCode2OnTheJoiningMacEndsBothSessionsWithoutASignature() async throws {
        let pair = try await SyncEnrollmentPair()
        let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
        for remaining in [2, 1, 0] {
            await XCTAssertThrowsAsync(try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.other),
                                            DeviceMessengerError.wrongCode(attemptsRemaining: remaining))
        }
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.codeMismatch))
        await XCTAssertThrowsAsync(try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join"),
                                        DeviceMessengerError.notAwaitingConfirmation)
        XCTAssertTrue(pair.joiner.identity.approvalReasons.isEmpty)
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.cancelledByPeer))
    }

    func testASubstitutedLinkLeadsToAMacWhoseCodesThePersonNeverSees() async throws {
        // The person means to join the member, but pastes an attacker's link. The attacker also
        // joins the member's session to relay, so each real Mac pairs with the attacker.
        let pair = try await SyncEnrollmentPair()
        let attackerMember = try pair.harness.makeDevice(.macOS)
        let attackerJoiner = try pair.harness.makeDevice(.macOS)
        let substituted = try await attackerMember.messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac")
        try await attackerJoiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: substituted.text, displayName: "Desk Mac")
        for _ in 0..<2 {
            for mac in [pair.member, attackerMember, attackerJoiner, pair.joiner] { try await mac.poll() }
        }
        guard case .showingJoinerCode(let shownOnJoiner, _, _) = await pair.joiner.syncPhase() else {
            return XCTFail("the joining Mac shows code 1 for its session with the attacker")
        }
        guard case .enteringJoinerCode = await pair.member.syncPhase() else { return XCTFail("the member asks for code 1") }
        // The code the person reads on the joining Mac is not the member's code 1.
        await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode(shownOnJoiner.formatted),
                                        DeviceMessengerError.wrongCode(attemptsRemaining: 2))
        // The member never shows a code 2, so the joining Mac has nothing to type and never signs.
        guard case .enteringJoinerCode = await pair.member.syncPhase() else { return XCTFail("no code 2 on the member") }
        XCTAssertTrue(pair.joiner.identity.approvalReasons.isEmpty)
        await XCTAssertNilAsync(await pair.joiner.syncResult())
    }

    func testCancellationBeforeKind3TellsThePeerAndAfterKind3SendsNothing() async throws {
        let early = try await SyncEnrollmentPair()
        _ = try await early.exchangeToCodes()
        await early.joiner.messenger.cancelSyncEnrollment()
        await XCTAssertEqualAsync(await early.joiner.syncPhase(), .ended(.cancelled))
        try await early.member.poll()
        await XCTAssertEqualAsync(await early.member.syncPhase(), .ended(.cancelledByPeer))

        let late = try await SyncEnrollmentPair()
        let result = try await late.complete()
        let sentBefore = late.harness.transport.sentEnvelopes.count
        await late.member.messenger.cancelSyncEnrollment()
        await late.joiner.messenger.cancelSyncEnrollment()
        XCTAssertEqual(late.harness.transport.sentEnvelopes.count, sentBefore, "no kind 4 follows kind 3")
        await XCTAssertEqualAsync(await late.member.syncPhase(), .ended(.cancelled))
        XCTAssertNotNil(result.sealedConfirmation)
    }

    func testAMemberCancellationEndsAJoiningMacThatAlreadySignedKind3() async throws {
        let pair = try await SyncEnrollmentPair()
        let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        // The member cancels before it fetched kind 3, so it will append no Add.
        await pair.member.messenger.cancelSyncEnrollment()
        try await pair.joiner.submit(try XCTUnwrap(joined.sealedConfirmation))
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.cancelledByPeer))
        let report = try await pair.member.poll()
        XCTAssertEqual(report.refusals, [.noSession])
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.cancelled))
    }

    func testACancelledPromptSignsNothingAndThePersonMayConfirmAgain() async throws {
        let pair = try await SyncEnrollmentPair()
        let code2 = try await pair.consentAndShowCode2(code1: try await pair.exchangeToCodes())
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        pair.joiner.identity.approvalBehavior = .cancel
        await XCTAssertThrowsAsync(try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join"),
                                   DeviceIdentityError.authenticationCancelled)
        guard case .memberCodeAccepted = await pair.joiner.syncPhase() else { return XCTFail("code 2 stays accepted") }
        pair.joiner.identity.approvalBehavior = .sign
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        XCTAssertEqual(pair.joiner.identity.approvalReasons, ["Join", "Join"])
        await XCTAssertThrowsAsync(try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join"),
                                   DeviceMessengerError.notAwaitingConfirmation, "kind 3 is never signed again")
        await XCTAssertEqualAsync(await pair.joiner.syncResult(), joined)
    }

    func testKind3BeforeConsentIsHeldUntilCode2IsShown() async throws {
        let pair = try await SyncEnrollmentPair()
        let code1 = try await pair.exchangeToCodes()
        try await pair.member.messenger.enterSyncEnrollmentCode(code1.formatted)
        // A joining Mac can derive code 2 itself; its kind 3 still waits for the member's consent.
        let code2 = try await XCTUnwrapAsync(await pair.joiner.messenger.testingSyncMemberCode())
        try await pair.joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await pair.joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        try await pair.joiner.submit(try XCTUnwrap(joined.sealedConfirmation))
        let held = try await pair.member.poll()
        XCTAssertEqual(held.held, 1)
        XCTAssertEqual(Array(held.outcomes.values), [.keptForSession])
        guard case .consent = await pair.member.syncPhase() else { return XCTFail("the member still asks for consent") }
        try await pair.member.consent()
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncResult()?.confirmation, joined.confirmation)
    }

    func testTheJoiningMacWithdrawsWithoutAChallenge() async throws {
        let pair = try await SyncEnrollmentPair()
        try await pair.joiner.messenger.joinSyncEnrollment(linkText: pair.link.text, displayName: "Desk Mac")
        pair.harness.clock.advance(by: 61)
        await pair.joiner.messenger.advanceSyncEnrollmentTimers()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.noChallenge))
        XCTAssertNotNil(pair.harness.transport.lastSent(.pairingWithdrawal, from: pair.joiner.id))
        try await pair.member.poll()
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.cancelledByPeer))
    }

    func testTheSessionExpiresTenMinutesAfterItStarted() async throws {
        let pair = try await SyncEnrollmentPair()
        _ = try await pair.exchangeToCodes()
        pair.harness.clock.advance(by: 10 * 60)
        await XCTAssertEqualAsync(await pair.member.syncPhase(), .ended(.expired))
        await XCTAssertThrowsAsync(try await pair.member.messenger.enterSyncEnrollmentCode("123456"),
                                        DeviceMessengerError.notAwaitingConfirmation)
        try await pair.joiner.poll()
        await XCTAssertEqualAsync(await pair.joiner.syncPhase(), .ended(.expired))
    }
}

/// A member that started an enrollment for `SyncTestData.library`, and a joining Mac.
final class SyncEnrollmentPair {
    let harness: DeviceHarness
    let member: SimulatedDevice
    let joiner: SimulatedDevice
    let link: SyncEnrollmentLink

    init(_ harness: DeviceHarness = DeviceHarness(), member: SimulatedDevice? = nil,
         onConfirmation: (@Sendable (SyncEnrollmentResult) async throws -> Void)? = nil) async throws {
        self.harness = harness
        self.member = try member ?? harness.makeDevice(.macOS)
        joiner = try harness.makeDevice(.macOS)
        link = try await self.member.messenger.startSyncEnrollment(libraryID: SyncTestData.library, displayName: "Studio Mac",
                                                                   onConfirmation: onConfirmation)
        // `PairingRuleTests.seal` and `open` find the session's pre-shared key here.
        harness.qr = link.pairing
    }

    /// The joining Mac pastes the link and both Macs exchange kinds 1, 2 and 9. Returns code 1.
    func exchangeToCodes() async throws -> PairingCode {
        try await joiner.messenger.joinSyncEnrollment(linkText: link.text, displayName: "Desk Mac")
        try await member.poll()
        try await joiner.poll()
        try await member.poll()
        return try await XCTUnwrapAsync(await joiner.shownJoinerCode())
    }

    /// The person types code 1 on the member and consents. Returns code 2.
    func consentAndShowCode2(code1: PairingCode) async throws -> PairingCode {
        try await member.messenger.enterSyncEnrollmentCode(code1.formatted)
        try await member.consent()
        guard case .showingMemberCode(let code2, _) = await member.syncPhase() else { throw DeviceMessengerError.notAwaitingConfirmation }
        return code2
    }

    /// Runs every step until the member verified kind 3; returns the joining Mac's result.
    func complete(confirms: Bool = true) async throws -> SyncEnrollmentResult {
        let code2 = try await consentAndShowCode2(code1: try await exchangeToCodes())
        try await joiner.messenger.enterSyncEnrollmentCode(code2.formatted)
        let joined = try await joiner.messenger.confirmSyncEnrollment(approvalReason: "Join")
        try await joiner.submit(try XCTUnwrap(joined.sealedConfirmation))
        try await member.poll()
        if confirms { _ = try await XCTUnwrapAsync(await member.syncResult()) }
        return joined
    }
}

extension SimulatedDevice {
    func syncPhase() async -> SyncEnrollmentPhase? { await messenger.syncEnrollmentPhase }

    func shownJoinerCode() async -> PairingCode? {
        if case .showingJoinerCode(let code, _, _) = await syncPhase() { return code }
        return nil
    }

    /// The member's person agrees to add the Mac whose code 1 matched.
    func consent() async throws {
        try await messenger.acceptSyncEnrollmentConsent(toAdd: try await XCTUnwrapAsync(await messenger.syncEnrollmentJoiner))
    }

    func submit(_ confirmation: DeviceEnvelope) async throws {
        try await messenger.submitSyncEnrollmentConfirmation(confirmation, permit: messenger.upgradeAccess.permit())
    }

    func syncResult() async -> SyncEnrollmentResult? {
        if case .confirmed(let result) = await syncPhase() { return result }
        return nil
    }
}

extension DeviceMessenger {
    /// Confirms with this Mac's own identity, as once the person has consented.
    func confirmSyncEnrollment(approvalReason: String, attempt: UUID? = nil) async throws -> SyncEnrollmentResult {
        let identity = identity
        return try await confirmSyncEnrollment(approvalReason: approvalReason, attempt: attempt) { _ in identity }
    }

    /// The code 2 this Mac derived, read from inside the module.
    func testingSyncMemberCode() -> PairingCode? { syncEnrollment?.session?.memberCode }
}

extension PairingCode {
    /// Six digits that are not this code.
    var other: String {
        let value = (value + 1) % 1_000_000
        let text = String(value)
        return String(repeating: "0", count: 6 - text.count) + text
    }
}

/// The expression throws exactly `expected`.
func XCTAssertThrowsAsync<T, E: Error & Equatable>(_ expression: @autoclosure () async throws -> T, _ expected: E, _ message: String = "",
                                                   file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("did not throw \(expected) \(message)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? E, expected, message, file: file, line: line)
    }
}
