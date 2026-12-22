import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the server, or a Mac that left, can put in the zone: it may delay the chain, and this Mac then
/// knows, but it never makes the Mac follow something else or stop for good before a Remove.
final class SyncChainHostileInputTests: SyncCoordinatorTestCase {
    /// A copy of the statement whose signature does not verify.
    private func badCopy(of statement: SyncStatement, for mac: SyncTestMac) async throws -> SyncFetchedRecord {
        var bytes = statement.bytes, record = try record(statement.recordName)
        bytes[statement.signedBytes.count] ^= 1
        record.body = try SyncStatement(bytes: bytes).sealed(membershipRecordKey: await key(of: mac))
        return record
    }

    private func key(of mac: SyncTestMac) async throws -> SymmetricKey {
        SyncKeys.membershipRecordKey(membershipKey: try await mac.pass.keyring.membershipKey, libraryID: SyncTestMac.libraryID)
    }

    /// A bad copy of the statement before a Remove, seen first, does not hide the Remove.
    func testABadCopyDoesNotHideARemove() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        let rotation = try await a.rotate(), good = try record(rotation.recordName)
        try await a.remove(c.admission)
        insert(try await badCopy(of: rotation, for: a))
        try await b.coordinator.refresh()
        let stopped = try await b.pass.chain
        XCTAssertEqual(stopped.path.count, 3)
        XCTAssertEqual(stopped.refusals[rotation.digest], .badSignature)
        XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), [rotation.recordName.text])
        try await b.relaunch()
        insert(good)
        try await b.coordinator.refresh()
        let (theirs, ours) = (try await b.pass, try await a.pass)
        XCTAssertEqual(theirs.chain.tip, ours.chain.tip)
        XCTAssertEqual(theirs.keyring.epochKeys, ours.keyring.epochKeys)
        XCTAssertEqual(try b.vault.syncSetAsideRecords(), [])
    }

    /// Envelopes are outside the signature, so a record can lose them; the chain goes on, and the keys
    /// are taken from a good copy once there is one.
    func testStrippedEnvelopesAreMissedAndTakenLater() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let rotation = try await a.rotate(), good = try record(rotation.recordName)
        var stripped = good
        stripped.envelopes = nil
        insert(stripped)
        try await b.coordinator.refresh()
        var pass = try await b.pass
        XCTAssertEqual(pass.chain.tip, rotation)
        XCTAssertEqual(pass.missingEnvelopes, [rotation.digest])
        XCTAssertEqual(Set(pass.keyring.epochKeys.keys), [1])
        insert(good)
        try await b.coordinator.refresh()
        pass = try await b.pass
        XCTAssertEqual(pass.missingEnvelopes, [])
        XCTAssertEqual(Set(pass.keyring.epochKeys.keys), [1, 2])
    }

    /// The tip is unsigned. Whatever it says, an append finds its place from the chain and replaces it.
    func testAFalseTipDoesNotStopAnAppend() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let old = try record(.tip)
        try await a.rotate()
        var junk = old
        junk.body = Data(count: 64)
        let unknown = try SyncStatement.Tip(position: 9, statementDigest: SyncTestMac.digest("unknown"))
            .sealed(membershipRecordKey: await key(of: a), libraryID: SyncTestMac.libraryID)
        for body in [old.body, junk.body, unknown] {
            var tip = old
            tip.body = body
            insert(tip)
            let rotation = try await b.rotate()
            try await a.coordinator.refresh()
            let seen = try await a.pass.chain.tip
            XCTAssertEqual(seen, rotation)
        }
        server.deleteRecord(named: SyncRecordName.tip.text, in: SyncTestMac.libraryID)
        try await b.rotate()
    }

    /// A withheld statement leaves those after it staged, and its writer's head, under an epoch this Mac
    /// lacks, stays closed. One in a format this version cannot read is known too.
    func testAStatementThisMacCannotFollowIsKnown() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        let rotation = try await a.rotate()
        server.withhold(from: "B") { $0 == rotation.recordName.text }
        try await a.remove(c.admission)
        insert(try await a.head())
        try await b.coordinator.refresh()
        var pass = try await b.pass
        XCTAssertEqual(pass.chain.path.count, 3)
        XCTAssertEqual(pass.chain.unlinked.count, 1)
        XCTAssertEqual(pass.evidence, [try a.admission: .unopened])
        XCTAssertFalse(pass.needsNewerVersion)
        server.release(to: "B")
        try await b.coordinator.refresh()
        pass = try await b.pass
        XCTAssertEqual(pass.chain.path.count, 5)
        XCTAssertEqual(pass.evidence, [:])

        let next = try await a.rotate()
        var newer = try record(next.recordName)
        newer.formatVersion = 2
        insert(newer)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            pass = try await b.pass
            XCTAssertTrue(pass.needsNewerVersion)
            XCTAssertEqual(pass.chain.path.count, 5)
            try await b.relaunch()
        }
    }

    /// Two Macs append after the same statement on a server that ignores change tags. Each keeps its own
    /// branch, and a third follows neither and adds nothing.
    func testAForkStopsAnAppend() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        server.ignoresChangeTags = true
        let hold = a.transport.holdNext(.send, at: .request)
        async let first = a.rotate()
        await hold.reached()
        let second = try await b.rotate()
        await hold.release()
        let own = try await first
        for (mac, tip) in [(a, own), (b, second)] {
            try await mac.coordinator.refresh()
            let chain = try await mac.pass.chain
            XCTAssertEqual(chain.tip, tip)
            XCTAssertTrue(chain.hasOpenFork)
        }
        let before = c.identity.approvals, grant = try await c.grant(.leave(.leaveSync))
        await assertThrows(SyncCoordinatorError.forkOpen) {
            try await c.coordinator.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.leaveSync, finalHead: nil)) }
        }
        XCTAssertNil(try c.stored)
        XCTAssertEqual(c.identity.approvals, before)
        let chain = try await c.pass.chain
        XCTAssertEqual(chain.forks.map(\.children), [[own.digest, second.digest].sorted()])
        XCTAssertEqual(chain.tip.kind, .add)
    }

    /// Heads as evidence of the chain, the last of each member only, and none of a Mac that left.
    func testHeadsAreEvidence() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        try await a.rotate()
        for mac in macs { try await mac.coordinator.refresh() }
        let admission = try b.admission, first = try await b.head(), fits = try await b.head()
        let cases: [(SyncFetchedRecord, SyncHeadEvidence?)] = [
            (try await b.head(epoch: 3), .unopened), (fits, nil), (try await b.head(at: 1, digest: SyncTestMac.digest("other")), .differs),
            (try await b.head(at: 9, digest: SyncTestMac.digest("other")), .ahead), (first, .ahead),
            (try await b.head(at: 0, digest: a.pass.chain.found.digest), nil),
            // Signed by another member than the one it speaks for.
            (try await c.head(at: 1, digest: SyncTestMac.digest("other"), as: b), nil),
            (try await b.head(at: 9, digest: SyncTestMac.digest("other")), .ahead)
        ]
        for (index, (head, evidence)) in cases.enumerated() {
            insert(head)
            try await a.coordinator.refresh()
            let pass = try await a.pass
            XCTAssertEqual(pass.evidence, evidence.map { [admission: $0] } ?? [:], "case \(index)")
        }
        try await a.relaunch()
        try await a.coordinator.refresh()
        var evidence = try await a.pass.evidence
        XCTAssertEqual(evidence, [admission: .ahead], "kept over a relaunch")
        try await a.remove(admission)
        evidence = try await a.pass.evidence
        XCTAssertEqual(evidence, [:], "B left")
    }
}
