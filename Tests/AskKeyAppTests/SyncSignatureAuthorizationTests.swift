import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the approval key signs for credential sync (credential-sync spec → Appending, Where the gates apply).
final class SyncSignatureAuthorizationTests: SyncCoordinatorTestCase {
    /// Signs a Leave, or `body`, at `position` through the grant, as an append does.
    @MainActor
    private func sign(_ mac: SyncTestMac, _ grant: SyncSignatureGrant?, _ body: SyncStatement.Body = .leave(.leaveSync, finalHead: nil),
                      at position: UInt32 = 1, in library: SyncID = SyncTestMac.libraryID) async -> Bool {
        await statement(mac, grant, body, at: position, in: library) != nil
    }

    @MainActor
    private func statement(_ mac: SyncTestMac, _ grant: SyncSignatureGrant?, _ body: SyncStatement.Body, at position: UInt32,
                           in library: SyncID = SyncTestMac.libraryID) async -> SyncStatement? {
        let before = mac.identity.approvals
        let statement = try? await SyncStatement.make(
            libraryID: library, position: position, predecessor: SyncTestMac.digest("\(position)"), signer: SyncTestMac.digest("signer"),
            createdAt: mac.clock.now(), body: body,
            envelopes: body.admitted == nil ? [] : [.init(recipient: .zero, digest: SyncTestMac.digest("envelope"))], recoveryEnvelope: nil,
            identity: SyncSigningIdentity(base: mac.identity, grant: grant), approvalReason: "")
        XCTAssertEqual(mac.identity.approvals - before, statement == nil ? 0 : 1)
        return statement
    }

    private func assert(_ expected: Bool, _ signed: Bool, _ message: String, line: UInt = #line) {
        XCTAssertEqual(signed, expected, message, line: line)
    }

    func testAGrantCoversEachOperationOnce() async throws {
        let a = try mac("A"), b = try mac("B"), c = try mac("C")
        let tag = SyncTestMac.digest("tag")
        func add(_ mac: SyncTestMac, _ tag: SyncDigest) -> SyncStatement.Body { .add(mac.member, enrollmentTag: tag, enrollerHeadCounter: 1) }
        let grant = try await a.grant(.leave(.leaveSync), .add(b.member, enrollmentTag: tag))
        assert(true, await sign(a, grant), "covered")
        assert(false, await sign(a, grant), "again at the same position")
        assert(true, await sign(a, grant, at: 3), "a replacement on a moved tip")
        assert(false, await sign(a, grant, at: 2), "before the last one")
        assert(false, await sign(a, grant, .leave(.localErase, finalHead: nil), at: 4), "another reason")
        assert(false, await sign(a, grant, at: 4, in: .random()), "another library")
        assert(false, await sign(a, grant, add(c, tag), at: 4), "another Mac")
        assert(false, await sign(a, grant, add(b, SyncTestMac.digest("other")), at: 4), "another enrollment")
        assert(true, await sign(a, grant, add(b, tag), at: 4), "its other operation")
        grant.complete(.leave(.leaveSync, finalHead: nil))
        assert(false, await sign(a, grant, at: 5), "once it is on the chain")
        assert(true, await sign(a, grant, add(b, tag), at: 5), "which ends no other operation")
        assert(false, await sign(a, nil), "without a grant")
        grant.end()
        assert(false, await sign(a, grant, add(b, tag), at: 6), "after the sheet closed")
    }

    func testAGrantEndsWithItsSession() async throws {
        let a = try mac("A")
        let grant = try await a.grant(.leave(.leaveSync))
        a.vault.endManagementSession()
        assert(false, await sign(a, grant), "the session ended")
        try a.vault.beginManagementSession(using: .accepted)
        assert(false, await sign(a, grant), "another session is not the one it was given in")
    }

    /// The grant of a cancelled join's Leave comes from what is stored alone, so it is the same after a relaunch.
    func testTheGrantOfACancelledJoin() async throws {
        let a = try mac("A"), b = try mac("B")
        try b.beginJoin(with: a)
        XCTAssertNil(SyncSignatureAuthorization.cancellationGrant(for: try XCTUnwrap(b.vault.unfinishedSyncJoin()), clock: b.clock))
        try b.cancelJoin(for: 60)
        let grants = [try b.cancellationGrant(), try b.cancellationGrant()], leave = SyncStatement.Body.leave(.joinCancelled, finalHead: nil)
        b.vault.endManagementSession()
        for grant in grants {
            assert(false, await sign(b, grant), "it signs no other Leave")
            assert(false, await sign(b, grant, leave, in: .random()), "nor one of another library")
            assert(true, await sign(b, grant, leave), "it outlives the session")
        }
        b.clock.advance(by: 60)
        for grant in grants + [try b.cancellationGrant()] {
            assert(false, await sign(b, grant, leave, at: 2), "and ends with the consent")
        }
    }

    /// From its end on the grant for an Add signs nothing, and what it signed is not sent.
    func testAGrantEndsAtItsTime() async throws {
        let a = try mac("A"), b = try mac("B"), tag = SyncTestMac.digest("tag"), end = a.clock.now().addingTimeInterval(60)
        let add = SyncStatement.Body.add(b.member, enrollmentTag: tag, enrollerHeadCounter: 1)
        let grant = try await a.authorization.grant([.add(b.member, enrollmentTag: tag)], in: SyncTestMac.libraryID, until: end,
                                                    clock: a.clock, reason: "synthetic")
        a.clock.advance(by: 59)
        let made = await statement(a, grant, add, at: 1), signed = try XCTUnwrap(made)
        XCTAssertTrue(grant.covers(signed))
        a.clock.advance(by: 1)
        XCTAssertFalse(grant.covers(signed))
        XCTAssertFalse(grant.isLive)
        assert(false, await sign(a, grant, add, at: 2), "at its end")
    }

    func testAGrantNeedsAFreshAuthenticationInAnOpenSession() async throws {
        let a = try mac("A")
        func authorization(_ authenticate: @escaping @MainActor () -> ManagementAuthenticationResult) -> SyncSignatureAuthorization {
            SyncSignatureAuthorization(vault: a.vault) { _, _ in authenticate() }
        }
        func grant(_ authorization: SyncSignatureAuthorization) async throws {
            _ = try await authorization.grant([.leave(.leaveSync)], in: SyncTestMac.libraryID, reason: "synthetic")
        }
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await grant(authorization { .cancelled }) }
        await assertThrows(DeviceIdentityError.authenticationFailed) { try await grant(authorization { .failed }) }
        await assertThrows(VaultError.managementAuthenticationRequired) {
            try await grant(authorization {
                a.vault.endManagementSession()
                try? a.vault.beginManagementSession(using: .accepted)
                return .authenticated(.allow)
            })
        }
        a.vault.endManagementSession()
        await assertThrows(VaultError.managementAuthenticationRequired) {
            try await grant(authorization {
                XCTFail("asked without a session")
                return .authenticated(.allow)
            })
        }
    }

    /// Kind 3, for the grant's library, this joiner and this enrollment alone. Phone pairing's approval bytes
    /// never pass.
    func testTheConfirmationIsSignedOnce() async throws {
        let a = try mac("A")
        let transcript = SyncTestMac.transcript("A")
        func bytes(_ library: SyncID, _ transcript: SyncDigest) -> Data {
            SyncEnrollmentDerivation.confirmationBytes(libraryID: library, joinerID: a.card.deviceID, transcript: transcript)
        }
        let own = bytes(SyncTestMac.libraryID, transcript)
        let grant = try await a.grant(.enrollmentConfirmation(a.card.deviceID, transcript: transcript))
        let signer = SyncSigningIdentity(base: a.identity, grant: grant)
        for (data, isSigned) in [(own + [0], false), (Data("AskKey pairing".utf8), false), (bytes(.random(), transcript), false),
                                 (bytes(SyncTestMac.libraryID, SyncTestMac.transcript("B")), false), (own, true), (own, false)] {
            let signature = try? await signer.signWithApprovalKey(data, reason: "synthetic")
            XCTAssertEqual(signature != nil, isSigned)
        }
        XCTAssertEqual(a.identity.approvals, 1)
        let b = try mac("B")
        let misplaced = SyncSigningIdentity(base: b.identity, grant: try await b.grant(.enrollmentConfirmation(a.card.deviceID, transcript: transcript)))
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await misplaced.signWithApprovalKey(own, reason: "synthetic") }
        XCTAssertEqual(b.identity.approvals, 0, "a Mac confirms only its own enrollment")
    }
}
