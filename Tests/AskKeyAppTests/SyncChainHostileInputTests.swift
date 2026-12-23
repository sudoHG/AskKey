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
        // Without the newest epoch key, B issues no envelope that its reader would have to refuse.
        let c = try mac("C")
        await assertThrows(SyncCoordinatorError.epochKeyMissing) { try await b.add(c) }
        XCTAssertEqual(b.identity.approvals, 0)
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

    /// A newer format may give a statement another type or lay its fields out anew, so nothing else about its record is
    /// judged: it stays staged for the update that reads it, and the Mac knows that it is there.
    func testANewerStatementIsKeptWhateverElseItsRecordSays() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        let statement = try record(try await a.rotate().recordName)
        server.deleteRecord(named: statement.name, in: SyncTestMac.libraryID)
        var mistyped = statement, bare = statement, misnamed = statement
        (mistyped.type, mistyped.formatVersion) = (.item, 2)
        (bare.body, bare.formatVersion) = (nil, 2)
        (misnamed.name, misnamed.formatVersion) = ("s_synthetic", 2)
        for newer in [mistyped, bare, misnamed] {
            let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
            try b.vault.stageSyncPage(SyncInboundPage(records: [newer]), binding: binding)
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                let pass = try await b.pass
                XCTAssertTrue(pass.needsNewerVersion, newer.name)
                XCTAssertEqual(try b.vault.syncStagedRows(binding: binding).map(\.name).filter { $0.hasPrefix("s_") }, [newer.name])
                XCTAssertEqual(try b.vault.syncSetAsideRecords(), [])
            }
            try b.write(#"DELETE FROM "sync_inbound""#)
        }
        // The same records in this version's format are no statement, whatever comes later.
        mistyped.formatVersion = 1
        let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
        try b.vault.stageSyncPage(SyncInboundPage(records: [mistyped]), binding: binding)
        try await b.coordinator.refresh()
        let pass = try await b.pass
        XCTAssertFalse(pass.needsNewerVersion)
        XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), [mistyped.name])
    }

    /// Whatever this Mac cannot read because it is newer, it neither writes beside nor over.
    func testANewerFormatStopsAnAppend() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        func assertStopped(_ message: String, _ append: () async throws -> SyncStatement?) async {
            let before = server.records(in: SyncTestMac.libraryID)
            await assertThrows(SyncCoordinatorError.needsNewerVersion) { try await append() }
            XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before, message)
        }
        let tip = try record(.tip)
        var newerTip = tip
        (newerTip.formatVersion, newerTip.body) = (2, nil)
        insert(newerTip)
        await assertStopped("a newer tip") { try await b.rotate() }
        XCTAssertNotNil(try b.stored)
        newerTip = tip
        newerTip.body = try SyncSealing.seal(Data([2]), key: await key(of: b), libraryID: SyncTestMac.libraryID, name: .tip, epoch: 0)
        insert(newerTip)
        await assertStopped("a tip that is newer once opened") { try await b.coordinator.finishAppend() }
        insert(tip)
        let rotation = try await b.coordinator.finishAppend()
        XCTAssertNotNil(rotation)

        // It arrives after this Mac read the chain and signed.
        let hold = b.transport.holdNext(.fetchRecords, at: .request)
        let append = Task { try await b.rotate() }
        await hold.reached()
        let next = try await a.rotate()
        var newer = try record(next.recordName)
        (newer.formatVersion, newer.body) = (2, nil)
        insert(newer)
        await assertStopped("a newer statement at the send") {
            await hold.release()
            return try await append.value
        }
        XCTAssertNotNil(try b.stored, "kept for a version that can read on")
        await assertStopped("the same append again") { try await b.coordinator.finishAppend() }

        let c = try mac("C"), signed = a.identity.approvals
        await assertStopped("known before signing") { try await a.add(c) }
        XCTAssertNil(try a.stored)
        XCTAssertEqual(a.identity.approvals, signed)
    }

    /// Nor does a Found, which reads nothing first.
    func testANewerRecordUnderItsNameStopsAFound() async throws {
        let a = try mac("A")
        try a.begin()
        a.transport.failNext(.send, with: .timedOut, after: 1)
        let grant = try await a.grant(.found(a.member))
        await assertThrows(SyncTransportError.timedOut) { try await a.coordinator.found(a.member, approvedBy: grant) }
        var newer = try record(SyncStatement(bytes: XCTUnwrap(a.stored)).recordName)
        newer.formatVersion = 2
        insert(newer)
        server.deleteRecord(named: SyncRecordName.tip.text, in: SyncTestMac.libraryID)
        let before = server.records(in: SyncTestMac.libraryID)
        await assertThrows(SyncCoordinatorError.needsNewerVersion) { try await a.coordinator.found(a.member, approvedBy: grant) }
        XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before)
        XCTAssertNotNil(try a.stored)
    }

    /// The server replays the old tip while the Remove of this Mac is there to read. A stored append is not
    /// sent before the chain is.
    func testAReplayedTipDoesNotSendPastARemoval() async throws {
        let macs = try await library("A", "B")
        let (a, b) = (macs[0], macs[1])
        a.transport.failNext(.send, with: .timedOut)
        await assertThrows(SyncTransportError.timedOut) { try await a.rotate() }
        let old = try record(.tip)
        try await b.remove(a.admission)
        insert(old)
        let before = server.records(in: SyncTestMac.libraryID)
        try await a.relaunch()
        let finished = try await a.coordinator.finishAppend()
        XCTAssertNil(finished)
        XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before)
        XCTAssertEqual(try a.vault.syncBinding()?.state, .removed)
    }

    /// The same once this Mac has followed the Remove of another one: nothing goes out beside it.
    func testAReplayedTipDoesNotSendBesideAKnownRemove() async throws {
        let macs = try await library("A", "B", "C")
        let (a, b, c) = (macs[0], macs[1], macs[2])
        a.transport.failNext(.send, with: .timedOut)
        await assertThrows(SyncTransportError.timedOut) { try await a.rotate() }
        let old = try record(.tip), removal = try await b.remove(c.admission)
        try await a.coordinator.refresh()
        insert(old)
        let before = server.records(in: SyncTestMac.libraryID)
        let finished = try await a.coordinator.finishAppend()
        XCTAssertNil(finished)
        XCTAssertEqual(server.records(in: SyncTestMac.libraryID), before)
        let next = try await a.rotate()
        XCTAssertEqual(next.predecessor, removal.digest)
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

    /// A Mac that joined after a fork took its Add's branch. A head on the other one counts as not updated.
    func testAHeadOnARejectedBranchIsNotUpdated() async throws {
        let macs = try await library("A", "B"), c = try mac("C"), d = try mac("D")
        let (a, b) = (macs[0], macs[1]), admission = try b.admission
        let fits = try await b.head()
        server.ignoresChangeTags = true
        let hold = b.transport.holdNext(.send, at: .request)
        let other = Task { try await b.add(d) }
        await hold.reached()
        try await a.add(c)
        await hold.release()
        _ = try await other.value
        insert(fits)
        try await c.join(addedBy: a)
        let rejected = try await b.head()
        insert(rejected)
        try await c.coordinator.refresh()
        let pass = try await c.pass, theirs = try await b.pass.chain.tip
        XCTAssertEqual(pass.chain.branch(of: theirs.digest), .rejected)
        XCTAssertEqual(pass.evidence, [:])
        let binding = try XCTUnwrap(c.vault.syncBinding()?.id)
        XCTAssertEqual(try c.vault.syncChainRows(binding: binding).heads[admission]?.claim?.counter, 1)
        XCTAssertEqual(try c.keptHead(admission)?.counter, 1)
        // The ID of a Mac that only the other branch added is nobody's here, and no sign of tampering.
        try await d.join(addedBy: b)
        insert(try await d.head())
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.stagedHeads, [])
        XCTAssertEqual(try c.setAside, [])

        // The final head that a Leave on this chain names counts, whatever the head itself says about the chain.
        let e = try mac("E"), version = try c.version(SyncTestMac.id("item"), [(c, 1)], content: SyncTestMac.content("SYNTHETIC-ONE"))
        try await c.add(e)
        try await e.join(addedBy: c)
        let final = try await c.signedHead(3, listing: [version.listing], at: theirs.position, digest: theirs.digest)
        insert(try await c.sealed(final))
        insert(try await c.sealed(version))
        try await c.leave(naming: final)
        try await e.coordinator.refresh()
        let branch = try await e.pass.chain.branch(of: theirs.digest)
        XCTAssertEqual(branch, .rejected)
        XCTAssertEqual(try e.keptHead(final.memberAdmission), final)
        XCTAssertEqual(try e.setAside, [])
        XCTAssertEqual(try e.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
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
