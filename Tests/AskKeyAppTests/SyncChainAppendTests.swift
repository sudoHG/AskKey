import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What becomes of an append whose answer was lost (credential-sync spec → Membership statements → Appending;
/// Where the gates apply).
final class SyncChainAppendTests: SyncCoordinatorTestCase {
    /// Stores an Add of `other` whose send gets no answer.
    @MainActor
    private func loseTheAdd(of other: SyncTestMac, by mac: SyncTestMac, _ grant: SyncSignatureGrant, reached: Bool) async throws -> Data {
        mac.transport.failNext(.send, with: .timedOut, after: reached ? 1 : 0)
        await assertThrows(SyncTransportError.timedOut) { try await mac.add(other, approvedBy: grant) }
        return try XCTUnwrap(try mac.stored)
    }

    @MainActor
    private func names() -> [String] { server.records(in: SyncTestMac.libraryID).map(\.name) }

    /// The stored bytes go out again, or the tip already names them; either way nothing more is signed.
    func testALostAnswerIsSettledWithoutSigning() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for (reached, relaunches) in [(false, false), (true, true), (false, true)] {
            let c = try mac("C \(reached) \(relaunches)")
            let stored = try await loseTheAdd(of: c, by: a, a.consent(toAdd: c), reached: reached), signed = a.identity.approvals
            if relaunches { try await a.relaunch() }
            // Only sending again needs a consent, which a relaunched flow asks for anew.
            let consent = relaunches && !reached ? try await a.consent(toAdd: c) : nil
            let settled = try await a.coordinator.finishAppend(approvedBy: consent)
            XCTAssertEqual(settled?.bytes, stored)
            XCTAssertEqual(a.identity.approvals, signed)
            XCTAssertNil(try a.stored)
            let nothing = try await a.coordinator.finishAppend()
            XCTAssertNil(nothing, "it is told once")
            try await c.join(addedBy: a)
        }
    }

    /// The App stopped after the statement came back in a page, and before that page was followed.
    /// The consent the relaunched flow brings has then done its work, whichever call finds it out.
    func testAStagedPageSettlesAfterARelaunch() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for finishes in [true, false] {
            let c = try mac("C \(finishes)"), stored = try await loseTheAdd(of: c, by: a, a.consent(toAdd: c), reached: true)
            let page = SyncInboundPage(records: [try record(SyncStatement(bytes: stored).recordName)])
            try a.vault.stageSyncPage(page, binding: XCTUnwrap(a.vault.syncBinding()?.id))
            try await a.relaunch()
            let consent = try await a.consent(toAdd: c), signed = a.identity.approvals
            if !finishes {
                await assertThrows(DeviceIdentityError.authenticationCancelled) { try await a.add(c, approvedBy: consent) }
            }
            let settled = try await a.coordinator.finishAppend(approvedBy: finishes ? consent : nil)
            XCTAssertEqual(settled?.bytes, stored)
            XCTAssertNil(try a.stored)
            XCTAssertFalse(consent.covers(try SyncStatement(bytes: stored)))
            XCTAssertEqual(a.identity.approvals, signed)
        }
    }

    /// The grant is asked again where the transport hands the batch over.
    func testAGrantThatEndsBeforeTheHandoffSendsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], before = server.records(in: SyncTestMac.libraryID)
        for endsSession in [false, true] {
            let c = try mac("C \(endsSession)"), grant = try await a.consent(toAdd: c)
            let hold = a.transport.holdNext(.send, at: .request)
            let append = Task { try await a.add(c, approvedBy: grant) }
            await hold.reached()
            if endsSession { a.vault.endManagementSession() } else { grant.end() }
            await hold.release()
            await assertThrows(SyncTransportError.stalePermit) { try await append.value }
            XCTAssertNotNil(try a.stored)
            let dropped = try await a.coordinator.finishAppend()
            XCTAssertNil(dropped)
            XCTAssertNil(try a.stored)
            XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before)
        }
    }

    /// The last check before the handoff waits for the database when it reads the binding. The trace runs inside
    /// that read, so the grant ends while the check is under way, and no earlier.
    func testAGrantThatEndsDuringTheLastCheckSendsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C"), before = server.records(in: SyncTestMac.libraryID)
        let grant = try await a.consent(toAdd: c), store = try a.vault.store
        let hold = a.transport.holdNext(.send, at: .request)
        let append = Task { try await a.add(c, approvedBy: grant) }
        await hold.reached()
        let statement = try SyncStatement(bytes: XCTUnwrap(a.stored))
        // Without a transaction, whose own end would be traced.
        store.db.inDatabase { $0.trace { _ in grant.end() } }
        XCTAssertTrue(grant.covers(statement), "not before the check")
        await hold.release()
        await assertThrows(SyncTransportError.stalePermit) { try await append.value }
        store.db.inDatabase { $0.trace(nil) }
        XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before)
    }

    /// The server has the batch when the grant ends. The answer is dropped, and the tip tells it later.
    func testAGrantThatEndsAfterTheHandoffIsSettledByTheTip() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C"), grant = try await a.consent(toAdd: c)
        let hold = a.transport.holdNext(.send, at: .reply)
        let append = Task { try await a.add(c, approvedBy: grant) }
        await hold.reached()
        grant.end()
        await hold.release()
        await assertThrows(SyncTransportError.stalePermit) { try await append.value }
        let stored = try XCTUnwrap(try a.stored), signed = a.identity.approvals
        let settled = try await a.coordinator.finishAppend()
        XCTAssertEqual(settled?.bytes, stored)
        XCTAssertNil(try a.stored)
        XCTAssertEqual(a.identity.approvals, signed)
        try await c.join(addedBy: a)
    }

    /// The fetch may leave out what this Mac saved itself. Its statement counts if it is there by name and
    /// opens.
    func testAnOwnStatementTheFetchLeavesOutIsSettled() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        for opens in [true, false] {
            let c = try mac("C \(opens)"), grant = try await a.consent(toAdd: c), tip = try record(.tip)
            let stored = try await loseTheAdd(of: c, by: a, grant, reached: true), name = try SyncStatement(bytes: stored).recordName
            grant.end()
            if opens {
                try await b.rotate()
            } else {
                var unreadable = try record(name)
                unreadable.body = Data("synthetic".utf8)
                for record in [unreadable, tip] { insert(record) }
            }
            let hold = a.transport.holdNext(.fetchRecords)
            let finishing = Task { try await a.coordinator.finishAppend() }
            await hold.reached()
            server.withhold(from: "A") { $0 == name.text }
            await hold.release()
            let settled = try await finishing.value
            XCTAssertEqual(settled?.bytes, opens ? stored : nil)
            XCTAssertNil(try a.stored)
            server.release(to: "A")
        }
    }

    /// Once its flow has ended, a stored statement with an approval signature is not sent, whoever calls.
    func testAnEndedFlowSendsNothing() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1]), c = try mac("C")
        let grant = try await a.consent(toAdd: c)
        let cancelled = try SyncStatement(bytes: try await loseTheAdd(of: c, by: a, grant, reached: false))
        grant.end()
        try await a.rotate()
        let kinds = try await a.pass.chain.path.map(\.kind)
        XCTAssertEqual(kinds, [.found, .add, .rotate])
        XCTAssertNil(try a.stored)

        let other = try SyncStatement(bytes: try await loseTheAdd(of: c, by: a, a.consent(toAdd: c), reached: false))
        try await a.relaunch()
        let dropped = try await a.coordinator.finishAppend(approvedBy: a.consent(toAdd: b))
        XCTAssertNil(dropped, "a consent to something else")
        XCTAssertNil(try a.stored)
        for statement in [cancelled, other] { XCTAssertFalse(names().contains(statement.recordName.text)) }

        b.transport.failNext(.send, with: .timedOut)
        let leaving = try await b.grant(.leave(.identityReset))
        await assertThrows(SyncTransportError.timedOut) {
            try await b.coordinator.append(approvedBy: leaving) { _ in SyncChainDraft(body: .leave(.identityReset, finalHead: nil)) }
        }
        try await b.relaunch()
        try await b.rotate()
        XCTAssertEqual(try b.vault.syncBinding()?.isMember, true)

        // What reached the server is on the chain, and is settled as such.
        let last = try await a.consent(toAdd: c), landed = try await loseTheAdd(of: c, by: a, last, reached: true)
        last.end()
        let settled = try await a.coordinator.finishAppend()
        XCTAssertEqual(settled?.bytes, landed)
    }

    /// A Found may still arrive late, so it is kept until a consent to it sends it.
    func testAFoundWaitsForItsConsent() async throws {
        let a = try mac("A")
        try a.begin()
        a.transport.failNext(.send, with: .timedOut)
        let grant = try await a.grant(.found(a.member))
        await assertThrows(SyncTransportError.timedOut) { try await a.coordinator.found(a.member, approvedBy: grant) }
        let stored = try a.stored
        try await a.relaunch()
        let nothing = try await a.coordinator.finishAppend()
        XCTAssertNil(nothing)
        grant.end()
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await a.coordinator.found(a.member, approvedBy: grant) }
        // A relaunched flow that draws another head ID or name cannot go on with it, and learns whom to ask for.
        let redrawn = SyncStatement.Member(card: a.card, headID: .random(), displayName: "another name")
        await assertThrows(DeviceIdentityError.authenticationCancelled) {
            try await a.coordinator.found(redrawn, approvedBy: a.grant(.found(redrawn)))
        }
        XCTAssertEqual(try a.stored, stored)
        XCTAssertEqual(names(), [])
        let member = try await a.coordinator.foundingMember
        XCTAssertEqual(member, a.member)
        let founder = try XCTUnwrap(member), found = try await a.coordinator.found(founder, approvedBy: a.grant(.found(founder)))
        XCTAssertEqual(found.bytes, stored)
        let settled = try await a.coordinator.foundingMember
        XCTAssertNil(settled)
    }

    /// A refresh that finds the statement on the chain first, or another append after it, refused or not,
    /// neither hides it from the caller nor leaves its approval to be used again.
    func testARefreshSettlesForTheCaller() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C")
        let grant = try await a.consent(toAdd: c)
        let stored = try await loseTheAdd(of: c, by: a, grant, reached: true), signed = a.identity.approvals
        try await a.coordinator.refresh()
        XCTAssertNil(try a.stored)
        a.transport.failNext(.send, with: .tooLarge)
        await assertThrows(SyncTransportError.tooLarge) { try await a.rotate() }
        try await a.rotate()
        let later = try await a.consent(toAdd: c)
        let settled = try await a.coordinator.finishAppend(approvedBy: later), nothing = try await a.coordinator.finishAppend()
        XCTAssertEqual(settled?.bytes, stored)
        XCTAssertNil(nothing)
        XCTAssertFalse(later.covers(try SyncStatement(bytes: stored)))
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await a.add(c, approvedBy: grant) }
        XCTAssertEqual(a.identity.approvals, signed)
    }

    /// The new epoch key was only in memory. It comes back from the stored envelopes, whatever the record on
    /// the server has lost since, and whichever read settles the append.
    func testANewEpochKeyOutlivesARelaunch() async throws {
        enum Settling: CaseIterable { case finish, refresh, stagedPage }
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        for settling in Settling.allCases {
            a.transport.failNext(.send, with: .timedOut, after: 1)
            await assertThrows(SyncTransportError.timedOut) { try await a.rotate() }
            try await b.coordinator.refresh()
            let stored = try XCTUnwrap(try a.stored)
            var stripped = try record(SyncStatement(bytes: stored).recordName)
            stripped.envelopes = nil
            insert(stripped)
            if settling == .stagedPage {
                try a.vault.stageSyncPage(SyncInboundPage(records: [stripped]), binding: XCTUnwrap(a.vault.syncBinding()?.id))
            }
            try await a.relaunch()
            if settling == .refresh { try await a.coordinator.refresh() }
            let settled = try await a.coordinator.finishAppend()
            XCTAssertEqual(settled?.bytes, stored)
            // Once more from storage, which the append has left by now.
            try await a.relaunch()
            try await a.coordinator.refresh()
            let (own, theirs) = (try await a.pass, try await b.pass)
            XCTAssertEqual(own.missingEnvelopes, [], "\(settling)")
            XCTAssertEqual(own.keyring.epochKeys, theirs.keyring.epochKeys, "\(settling)")
        }
        let epochs = try await a.pass.keyring.epochKeys.keys.sorted()
        XCTAssertEqual(epochs, [1, 2, 3, 4])
    }

    /// Envelopes their reader would refuse are never signed for.
    func testADraftThatDoesNotFitSignsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C"), member = c.member
        let grant = try await a.consent(toAdd: c), signed = a.identity.approvals
        let transcript = SyncTestMac.transcript(c.name), tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
        for (given, extra) in [(nil, []), (SyncTestMac.transcript("D"), []), (transcript, [2])] as [(SyncDigest?, [UInt32])] {
            await assertThrows(SyncCoordinatorError.invalidDraft) {
                try await a.coordinator.append(approvedBy: grant) { pass in
                    let beyond = Dictionary(uniqueKeysWithValues: extra.map { ($0, SymmetricKey(size: .bits256)) })
                    return SyncChainDraft(body: .add(member, enrollmentTag: tag, enrollerHeadCounter: 1),
                                          epochKeys: pass.keyring.epochKeys.merging(beyond) { $1 }, transcript: given)
                }
            }
        }
        XCTAssertNil(try a.stored)
        XCTAssertEqual(a.identity.approvals, signed)
    }

    /// A read by name that fails ends completeness like any other. A statement CloudKit finds too large fails
    /// for good, and does not keep the next one from being sent.
    func testAFailedCall() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        a.transport.failNext(.fetchRecords, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await a.rotate() }
        var isComplete = await a.coordinator.isComplete
        XCTAssertFalse(isComplete)
        a.clock.advance(by: SyncTransportWait.standard)
        a.transport.failNext(.send, with: .tooLarge)
        await assertThrows(SyncTransportError.tooLarge) { try await a.coordinator.finishAppend() }
        XCTAssertNil(try a.stored)
        try await a.rotate()
        isComplete = await a.coordinator.isComplete
        XCTAssertTrue(isComplete)
    }
}
