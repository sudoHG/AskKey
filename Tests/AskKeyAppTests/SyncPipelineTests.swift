import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a fetch stages reaches the credentials, and the coordinator says when it all has (credential-sync spec →
/// Receiving; Transport seam → Applied). Two or more Macs with real libraries over one in-memory server. Synthetic
/// values only.
final class SyncPipelineTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// A creates, edits and deletes a credential; B follows, and keeps no row of it.
    func testWhatOneMacWritesReachesAnother() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item")
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        XCTAssertEqual(try b.vault.syncServerRecord(itemID: id)?.systemFields, try record(.item(id)).systemFields)
        var isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.stagedItems, [])

        insert(try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-edit, ask"])
        insert(try await a.sealed(try a.version(id, [(a, 3)], content: nil)))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-edit, ask (deleted)"])
        isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncEvents().count, 3)
    }

    // MARK: Rows

    /// A leaver's version and a branch without its original keep their row by rule and are offered in every pass; the fetch
    /// is applied nevertheless. Only the last copy of a record stays, and none once it is decided.
    func testRowsKeptByRuleStayAndAreOfferedAgain() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let leaver = Mac.id("leaver"), origin = Mac.id("origin"), branch = Mac.id("branch")
        insert(try await c.item(leaver, [(c, 1)], "SYNTHETIC-LEAVER"))
        insert(try await a.sealed(try a.version(branch, [(a, 2)], kind: .branch, origin: origin,
                                                content: Mac.content("SYNTHETIC-ORIGIN", "synthetic-branch"))))
        let grant = try await c.grant(.leave(.leaveSync))
        try await c.coordinator.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.leaveSync, finalHead: nil)) }
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied)
            XCTAssertEqual(try b.stagedItems.sorted(), [leaver, branch].map { SyncRecordName.item($0).text }.sorted())
            XCTAssertEqual(try b.credentials, [])
            insert(try record(.item(leaver)))
        }
        try await a.coordinator.refresh()
        try await a.rotate()
        insert(try await a.item(origin, [(a, 1)], "SYNTHETIC-ORIGIN"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [leaver], "the Rotate lists nothing")
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [origin])
    }

    /// A branch whose name sorts before its original's is met again once the original has applied, so its restriction
    /// never waits for the next fetch.
    func testABranchFetchedWithItsOriginalAppliesInTheSamePass() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let origin = Mac.id("z origin"), branch = Mac.id("a branch")
        XCTAssertLessThan(SyncRecordName.item(branch).text, SyncRecordName.item(origin).text)
        insert(try await a.item(origin, [(a, 1)], "SYNTHETIC-ORIGIN", permission: .allowed))
        insert(try await a.sealed(try a.version(branch, [(a, 2)], kind: .branch, origin: origin, content: Mac.content(
            "SYNTHETIC-ORIGIN", "synthetic-branch", permission: .hidden))))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [origin])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ORIGIN = synthetic-value, hidden"])
        XCTAssertEqual(try b.stagedItems, [])
    }

    /// Copies of a record go in fetch order, and one that is decided takes the earlier ones with it.
    func testALaterCopyTakesTheEarlierOnesWithIt() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item")
        var closed = try await a.item(id, [(a, 1)], "SYNTHETIC-ONE")
        closed.epoch = 2
        // Epoch 2 is beyond the chain, so the first copy waits, and the second one decides the record.
        insert(closed)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems.count, 1)
        XCTAssertEqual(try b.vault.syncSetAsideRecords(), [])
        insert(try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-second"))
        a.transport.pageSize = 1
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-second, ask"])

        // The set-aside mark is the last copy's alone: a good one after a bad one leaves none, a bad one after a good one does.
        let good = try await a.item(id, [(a, 3)], "SYNTHETIC-ONE", "synthetic-third")
        var bad = good
        bad.body = Data(count: 64)
        let orders: [(copies: [SyncFetchedRecord], marked: Bool)] = [([bad, good], false), ([good, bad], true)]
        for (copies, marked) in orders {
            try stage(copies, on: b)
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncSetAsideRecords().count, marked ? 1 : 0)
            XCTAssertEqual(try b.stagedItems, [])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-third, ask"])
        }
    }

    /// Stages records as a fetch would, several copies of one included.
    func stage(_ records: [SyncFetchedRecord], deletions: [String] = [], on mac: Mac) throws {
        let binding = try XCTUnwrap(mac.vault.syncBinding()?.id)
        for (index, record) in records.enumerated() {
            var record = record
            record.systemFields = Data("staged \(index)".utf8)
            try mac.vault.stageSyncPage(SyncInboundPage(records: [record]), binding: binding)
        }
        if !deletions.isEmpty { try mac.vault.stageSyncPage(SyncInboundPage(records: [], deletions: deletions), binding: binding) }
    }

    /// A record deleted on the server takes nothing away here: only the server's record is forgotten, so the next save
    /// creates it. While an earlier copy stays staged, so does the deletion, because that copy would bring the old
    /// system fields back.
    func testADeletedRecordIsOnlyForgotten() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item"), name = SyncRecordName.item(id).text
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        XCTAssertNotNil(try b.vault.syncServerRecord(itemID: id))
        server.deleteRecord(named: name, in: Mac.libraryID)
        try await b.coordinator.refresh()
        XCTAssertNil(try b.vault.syncServerRecord(itemID: id))
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        XCTAssertEqual(try b.stagedItems, [])

        // The record is there again after its deletion.
        try stage([], deletions: [name], on: b)
        try stage([try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-second")], on: b)
        try await b.coordinator.refresh()
        XCTAssertNotNil(try b.vault.syncServerRecord(itemID: id))
        XCTAssertEqual(try b.stagedItems, [])

        // C's version waits for the Rotate, and its record goes meanwhile.
        try stage([try await c.item(id, [(a, 2), (c, 1)], "SYNTHETIC-ONE", "synthetic-leaver")], deletions: [name], on: b)
        let grant = try await c.grant(.leave(.leaveSync))
        try await c.coordinator.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.leaveSync, finalHead: nil)) }
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertNil(try b.vault.syncServerRecord(itemID: id))
            XCTAssertEqual(try b.stagedItems, [name, name])
        }
        try await a.coordinator.refresh()
        try await a.rotate()
        try await b.coordinator.refresh()
        XCTAssertNil(try b.vault.syncServerRecord(itemID: id))
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [id])
    }

    // MARK: Set aside

    /// A record that does not open stays while the chain may still explain it, and is set aside once it is current.
    /// Each reason that it is not is taken away in turn.
    func testARecordThatDoesNotOpenWaitsForACurrentChain() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item"), name = SyncRecordName.item(id).text
        func assertWaits(_ waits: Bool, _ message: String, line: UInt = #line) throws {
            XCTAssertEqual(try b.stagedItems, waits ? [name] : [], message, line: line)
            XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), waits ? [] : [name], message, line: line)
        }
        func plant() async throws {
            try b.vault.clearSyncSetAside(recordNames: [name])
            var bad = try await a.item(id, [(a, 1)], "SYNTHETIC-ONE")
            bad.body = Data(count: 64)
            try stage([bad], on: b)
        }
        try await plant()
        b.transport.failNext(.fetch, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
        try assertWaits(true, "an incomplete fetch")
        try await b.coordinator.refresh()
        try assertWaits(false, "a current chain")

        // A statement whose predecessor is withheld.
        try await plant()
        let first = try await a.rotate()
        server.withhold(from: "B") { $0 == first.recordName.text }
        try await a.rotate()
        try await b.coordinator.refresh()
        try assertWaits(true, "a statement that could still link")
        server.release(to: "B")
        try await b.coordinator.refresh()
        try assertWaits(false, "linked")

        // An envelope for this Mac that does not arrive.
        try await plant()
        let rotation = try await a.rotate(), good = try record(rotation.recordName)
        var bare = good
        bare.envelopes = nil
        insert(bare)
        try await b.coordinator.refresh()
        try assertWaits(true, "a missing envelope")
        insert(good)
        try await b.coordinator.refresh()
        try assertWaits(false, "the envelope is here")

        // An epoch beyond the chain's.
        try b.vault.clearSyncSetAside(recordNames: [name])
        var beyond = try await a.item(id, [(a, 1)], "SYNTHETIC-ONE")
        beyond.epoch = 9
        try stage([beyond], on: b)
        try await b.coordinator.refresh()
        try assertWaits(true, "an epoch beyond the chain's")

        // A statement in a newer format, which only an update ends.
        try b.write(#"DELETE FROM "sync_inbound""#)
        try await plant()
        var newer = try record(try await a.rotate().recordName)
        newer.formatVersion = 2
        insert(newer)
        try await b.coordinator.refresh()
        try assertWaits(true, "a newer statement")
    }

    /// Staged statements that can never join the chain do not keep it from being current: those below a branch that C's
    /// own Add rejected, and those of a second Found.
    func testAStatementThatCannotLinkKeepsNothingWaiting() async throws {
        let macs = try await library("A", "B"), c = try mac("C"), d = try mac("D"), a = macs[0], b = macs[1]
        server.ignoresChangeTags = true
        let hold = b.transport.holdNext(.send, at: .request)
        let other = Task { try await b.add(d) }
        await hold.reached()
        try await a.add(c)
        await hold.release()
        _ = try await other.value
        try await b.rotate()
        let key = SyncKeys.membershipRecordKey(membershipKey: try await a.pass.keyring.membershipKey, libraryID: Mac.libraryID)
        var stray = SyncDigest.zero
        let bodies: [SyncStatement.Body] = [.found(b.member), .leave(.leaveSync, finalHead: nil)]
        for (position, body) in bodies.enumerated() {
            let statement = try await SyncStatement.make(
                libraryID: Mac.libraryID, position: UInt32(position), predecessor: stray, signer: position == 0 ? .zero : stray,
                createdAt: b.clock.now(), body: body,
                envelopes: position == 0 ? [.init(recipient: .zero, digest: Mac.digest("envelope"))] : [], recoveryEnvelope: nil,
                identity: b.identity, approvalReason: "")
            insert(SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: 1, epoch: 0,
                                     body: try statement.sealed(membershipRecordKey: key), systemFields: Data()))
            stray = statement.digest
        }
        try await c.join(addedBy: a)
        var bad = try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE")
        bad.body = Data(count: 64)
        insert(bad)
        try await c.coordinator.refresh()
        let binding = try XCTUnwrap(c.vault.syncBinding()?.id)
        XCTAssertEqual(Set(try c.vault.syncStagedRows(binding: binding).map(\.name).filter { $0.hasPrefix("s_") }).count, 3)
        XCTAssertEqual(try c.vault.syncSetAsideRecords().map(\.recordName), [bad.name])
    }

    /// An open fork keeps the chain from being current, since the branch the person chooses may explain the record.
    func testAnOpenForkKeepsTheChainFromBeingCurrent() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], name = SyncRecordName.item(Mac.id("item")).text
        server.ignoresChangeTags = true
        let hold = a.transport.holdNext(.send, at: .request)
        async let first = a.rotate()
        await hold.reached()
        _ = try await b.rotate()
        await hold.release()
        _ = try await first
        var bad = try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE")
        bad.body = Data(count: 64)
        insert(bad)
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.stagedItems, [name])
        let isApplied = await c.coordinator.isApplied
        XCTAssertTrue(isApplied, "kept by rule")
    }

    /// The Add of an item's writer is withheld: the item waits, and applies with the Add. A writer that a current chain
    /// does not know has its record set aside.
    func testAnItemOfAnUnknownWriterWaitsForItsAdd() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), id = Mac.id("item")
        // Something after the Add tells B that the chain goes on.
        let add = try await a.add(c)
        server.withhold(from: "B") { $0 == add.recordName.text }
        try await c.join(addedBy: a)
        try await a.rotate()
        insert(try await c.item(id, [(c, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(id).text])
        XCTAssertEqual(try b.vault.syncSetAsideRecords(), [])
        server.release(to: "B")
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])

        let unknown = try SyncItemVersion.make(
            kind: .credential, libraryID: Mac.libraryID, itemID: Mac.id("unknown"), originID: nil, writerAdmission: Mac.digest("nobody"),
            firstEpoch: 1, writtenAt: a.clock.now(), vector: SyncVersionVector([a.identity.deviceID: 9]), resolves: [], contentFormat: 1,
            content: Mac.content("SYNTHETIC-TWO"), identity: a.identity)
        insert(try await a.sealed(unknown))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), [SyncRecordName.item(Mac.id("unknown")).text])
        XCTAssertEqual(try b.stagedItems, [])
    }

    /// Without a valid name or a body no chain ever explains a record, so it goes at once, also after an incomplete fetch.
    /// One in a newer format stays whatever else is wrong with it.
    func testARecordWithoutANameOrABodyIsSetAsideAtOnce() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var bare = try await a.item(Mac.id("bare"), [(a, 1)], "SYNTHETIC-BARE")
        bare.body = nil
        var misnamed = bare, mistyped = bare, newer = bare, newerMisnamed = bare
        misnamed.name = "i_not-canonical"
        mistyped.name = SyncRecordName.item(Mac.id("mistyped")).text
        (mistyped.type, mistyped.body) = (.head, Data(count: 64))
        (newer.name, newer.formatVersion) = (SyncRecordName.item(Mac.id("newer")).text, 2)
        (newerMisnamed.name, newerMisnamed.formatVersion) = ("zzz", 2)
        try stage([bare, misnamed, mistyped, newer, newerMisnamed], deletions: ["gone"], on: b)
        b.transport.failNext(.fetch, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
        XCTAssertEqual(Set(try b.vault.syncSetAsideRecords().map(\.recordName)), [bare.name, misnamed.name, mistyped.name])
        try await b.coordinator.refresh()
        let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
        XCTAssertEqual(try b.vault.syncStagedRows(binding: binding).map(\.name).sorted(), [newer.name, newerMisnamed.name].sorted())
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
    }

    /// A newer format inside the seal: an item this version cannot read at all stays staged, like one whose record says so.
    /// One whose content alone is newer is known, with its writer and vector, so it is held and its row goes.
    func testNewerFormatsInsideTheSealAreKeptOrHeld() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let newer = Mac.id("newer"), content = Mac.id("content"), name = SyncRecordName.item(newer)
        var bytes = try a.version(newer, [(a, 1)], content: Mac.content("SYNTHETIC-NEWER")).bytes
        bytes[bytes.startIndex] = 2
        let keys = try await a.pass.keyring.epochKeys
        let key = SyncKeys.contentKey(epochKey: try XCTUnwrap(keys[1]), libraryID: Mac.libraryID, epoch: 1)
        var record = try await a.item(newer, [(a, 1)], "SYNTHETIC-NEWER")
        record.body = try SyncSealing.seal(try SyncSealing.pad(bytes), key: key, libraryID: Mac.libraryID, name: name, epoch: 1)
        insert(record)
        insert(try await a.sealed(try a.version(content, [(a, 1)], content: Data("synthetic".utf8), contentFormat: 2)))
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.stagedItems, [name.text])
            XCTAssertEqual(try b.vault.store.readSyncTables { try $0.heldRows() }.map(\.reason), [.newerFormat])
            XCTAssertEqual(try b.credentials, [])
            XCTAssertEqual(try b.vault.syncSetAsideRecords(), [])
            XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied)
        }
    }
}
