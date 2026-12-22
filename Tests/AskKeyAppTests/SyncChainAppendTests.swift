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
    func testAStagedPageSettlesAfterARelaunch() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C")
        let stored = try await loseTheAdd(of: c, by: a, a.consent(toAdd: c), reached: true)
        let page = SyncInboundPage(records: [try record(SyncStatement(bytes: stored).recordName)])
        try a.vault.stageSyncPage(page, binding: XCTUnwrap(a.vault.syncBinding()?.id))
        try await a.relaunch()
        let settled = try await a.coordinator.finishAppend()
        XCTAssertEqual(settled?.bytes, stored)
        XCTAssertNil(try a.stored)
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
        XCTAssertEqual(try a.stored, stored)
        XCTAssertEqual(names(), [])
        let found = try await a.coordinator.found(a.member, approvedBy: a.grant(.found(a.member)))
        XCTAssertEqual(found.bytes, stored)
    }

    /// A refresh that finds the statement on the chain first, or another append after it, neither hides it
    /// from the caller nor leaves its approval to be used again.
    func testARefreshSettlesForTheCaller() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C")
        let grant = try await a.consent(toAdd: c)
        let stored = try await loseTheAdd(of: c, by: a, grant, reached: true), signed = a.identity.approvals
        try await a.coordinator.refresh()
        XCTAssertNil(try a.stored)
        try await a.rotate()
        let settled = try await a.coordinator.finishAppend(), nothing = try await a.coordinator.finishAppend()
        XCTAssertEqual(settled?.bytes, stored)
        XCTAssertNil(nothing)
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await a.add(c, approvedBy: grant) }
        XCTAssertEqual(a.identity.approvals, signed)
    }

    /// The new epoch key was only in memory. It comes back from the stored envelopes, whatever the record on
    /// the server has lost since.
    func testANewEpochKeyOutlivesARelaunch() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        a.transport.failNext(.send, with: .timedOut, after: 1)
        await assertThrows(SyncTransportError.timedOut) { try await a.rotate() }
        try await b.coordinator.refresh()
        let name = try SyncStatement(bytes: try XCTUnwrap(try a.stored)).recordName
        var stripped = try record(name)
        stripped.envelopes = nil
        insert(stripped)
        try await a.relaunch()
        _ = try await a.coordinator.finishAppend()
        let (own, theirs) = (try await a.pass, try await b.pass)
        XCTAssertEqual(own.missingEnvelopes, [])
        XCTAssertEqual(Set(own.keyring.epochKeys.keys), [1, 2])
        XCTAssertEqual(own.keyring.epochKeys, theirs.keyring.epochKeys)
    }

    /// A read by name that fails ends completeness like any other. A statement CloudKit finds too large fails
    /// for good, and does not keep the next one from being sent.
    func testAFailedCall() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        a.transport.failNext(.fetchRecords, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await a.rotate() }
        var isComplete = await a.coordinator.isComplete
        XCTAssertFalse(isComplete)
        a.transport.failNext(.send, with: .tooLarge)
        await assertThrows(SyncTransportError.tooLarge) { try await a.coordinator.finishAppend() }
        XCTAssertNil(try a.stored)
        try await a.rotate()
        isComplete = await a.coordinator.isComplete
        XCTAssertTrue(isComplete)
    }
}
