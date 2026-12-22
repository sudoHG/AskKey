import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A pass that does not hold everything at once (credential-sync spec → Receiving): what it leaves is the same, and
/// what a hostile writer stages neither fills the memory nor hides what comes after it.
extension SyncPipelineTests {
    func testABatchHoldsAtMostItsBudgetAndAlwaysOneRow() {
        func batches(_ sizes: [Int], _ limit: Int) -> [[Int]] {
            SyncStagedRow.batches(sizes.enumerated().map { SyncStagedRow(sequence: Int64($0), name: "", byteCount: $1) }, limit: limit)
                .map { $0.map(\.byteCount) }
        }
        XCTAssertEqual(SyncStagedRow.budget, 64 * 1_024 * 1_024)
        XCTAssertEqual(batches([], 10), [])
        XCTAssertEqual(batches([4, 6, 1, 20, 3, 7, 1], 10), [[4, 6], [1], [20], [3, 7], [1]])
        XCTAssertEqual(batches([20, 20], 10), [[20], [20]])
    }

    /// Every row in a batch of its own leaves what one batch leaves: the split swap is settled by the collision retry at
    /// the end, and the branch meets its original.
    func testABudgetOfOneRowEndsInTheSameState() async throws {
        let b = try await eventful(budget: 1)
        try await b.relaunch()
        try await b.coordinator.refresh()
        let state = try await b.state
        XCTAssertEqual(state, settledState)
    }

    /// Two batches claim one free name. The lower record name has it in every library, whichever came first, and the
    /// other one is held.
    func testTwoBatchesThatShareANameFollowTheRecordNames() async throws {
        for budget in [1, SyncStagedRow.budget] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            b.budget = budget
            try await b.relaunch()
            try await b.coordinator.refresh()
            for (id, value) in [("z last", "synthetic-z"), ("a first", "synthetic-a")] {
                try stage([try await a.item(Mac.id(id), [(a, 1)], "SYNTHETIC-ONE", value)], on: b)
            }
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-a, ask"], "budget \(budget)")
            XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [Mac.id("z last")])
            XCTAssertEqual(try b.stagedItems, [])
        }
    }

    /// The size is that of the stored row, known before the row is read; rows nobody asks for are never read.
    func testRowsAreMeasuredBeforeTheyAreRead() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try stage([try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE", String(repeating: "x", count: 30_000))], on: b)
        let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
        let row = try XCTUnwrap(b.vault.syncStagedRows(binding: binding).first)
        XCTAssertGreaterThan(row.byteCount, 30_000)
        XCTAssertEqual(try b.vault.syncChainRows(binding: binding).staged, [row])

        // A head under an ID that the chain gave nobody is not even opened, while the chain may still explain it.
        var stranger = try await a.head()
        stranger.name = SyncRecordName.head(Mac.id("stranger")).text
        try stage([stranger], on: b)
        try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, [stranger.name])
        b.transport.failNext(.fetch, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await b.coordinator.refresh() }
        XCTAssertEqual(try b.vault.syncStagedRows(binding: binding).map(\.name), [stranger.name])
    }

    // MARK: The chain

    /// Statements a member signed that name a predecessor nobody ever gets.
    private func strays(_ count: Int, by mac: Mac) async throws -> [SyncFetchedRecord] {
        let key = SyncKeys.membershipRecordKey(membershipKey: try await mac.pass.keyring.membershipKey, libraryID: Mac.libraryID)
        var records = [SyncFetchedRecord]()
        for index in 0..<count {
            let statement = try await SyncStatement.make(
                libraryID: Mac.libraryID, position: 7, predecessor: Mac.digest("nowhere \(index)"), signer: try mac.admission,
                createdAt: mac.clock.now(), body: .leave(.leaveSync, finalHead: nil), envelopes: [], recoveryEnvelope: nil,
                identity: mac.identity, approvalReason: "")
            records.append(SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: 1, epoch: 0,
                                             body: try statement.sealed(membershipRecordKey: key), systemFields: Data()))
        }
        return records
    }

    /// A flood of statements that never link, garbage and one in a newer format among them, on both sides of a rotation and
    /// a Remove: B follows both whatever fits into its budget, appends between them, withdraws what the removed Mac wrote,
    /// and still knows what it read before the last window. C, whose Add is in the flood, joins through it.
    func testStatementsThatNeverLinkHideNothing() async throws {
        let macs = try await library("A", "B", "D"), a = macs[0], b = macs[1], d = macs[2], c = try mac("C")
        insert(try await d.item(Mac.id("item"), [(d, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        let flood = try await strays(12, by: a), size = try XCTUnwrap(flood[0].body).count
        for mac in [b, c] { mac.budget = size * 3 }
        try await b.relaunch()
        flood.prefix(6).forEach(insert)
        try await a.rotate()
        let rotation = try await b.rotate()
        try await a.coordinator.refresh()
        var theirs = try await a.pass.chain.tip
        XCTAssertEqual(theirs, rotation)
        flood.suffix(6).forEach(insert)
        try await a.remove(d.admission)
        try await a.add(c)
        var newer = flood[0]
        (newer.name, newer.formatVersion) = (SyncRecordName.statement(Mac.digest("newer")).text, 2)
        insert(newer)
        let garbage = (0..<6).map { index in
            var record = flood[0]
            record.name = SyncRecordName.statement(Mac.digest("garbage \(index)")).text
            return record
        }
        garbage.forEach(insert)
        try await b.coordinator.refresh()

        let binding = try XCTUnwrap(b.vault.syncBinding()?.id)
        var ours = try await a.pass.chain.tip
        theirs = try await b.pass.chain.tip
        XCTAssertEqual(theirs, ours)
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [Mac.id("item")])
        XCTAssertEqual(Set(try b.vault.syncStagedRows(binding: binding).map(\.name)), Set(flood.map(\.name) + [newer.name]),
                       "they stay staged")
        XCTAssertEqual(Set(try b.vault.syncSetAsideRecords().map(\.recordName)), Set(garbage.map(\.name)))
        let pass = try await b.pass
        XCTAssertTrue(pass.mayStillGrow, "one of them could still link, for all B knows")
        XCTAssertTrue(pass.needsNewerVersion)

        try await c.join(addedBy: a)
        theirs = try await c.pass.chain.tip
        ours = try await a.pass.chain.tip
        XCTAssertEqual(theirs, ours)
    }

    /// The windows of a member's pass over the flood: each statement in one of them, none above the budget, and the new ones
    /// that link first, in their order, though the server sent them last and backwards. Statements it has already are no
    /// exception, however many copies of them are staged.
    func testTheWindowsOfAChainPassKeepToTheBudget() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let flood = try await strays(6, by: a)
        var later = [SyncStatement]()
        for _ in 0..<3 { later.append(try await a.rotate()) }
        let line = try later.map { try record($0.recordName) }
        let known = try await b.pass.chain.path.map { try record($0.recordName) }
        try stage(known + known + known + flood + line.reversed(), on: b)
        let binding = try XCTUnwrap(b.vault.syncBinding()?.id), admission = try b.admission, last = try await b.pass
        let rows = try b.vault.syncChainRows(binding: binding)
        func windows(_ limit: Int) throws -> [[SyncStagedRow]] {
            try SyncChainPass.windows(rows, limit: limit, load: { try b.vault.syncStagedRecord($0, binding: binding) }, admission: admission,
                                      opening: nil, after: last, identity: b.identity)
        }
        XCTAssertEqual(try windows(.max), [rows.staged])
        let limit = try XCTUnwrap(rows.staged.map(\.byteCount).max()) * 2, split = try windows(limit)
        XCTAssertGreaterThan(split.count, 2)
        XCTAssertEqual(split.flatMap { $0 }.map(\.sequence).sorted(), rows.staged.map(\.sequence))
        XCTAssertTrue(split.allSatisfy { window in window.reduce(0) { $0 + $1.byteCount } <= limit })
        XCTAssertEqual(Array(split.flatMap { $0 }.map(\.name).prefix(3)), line.map(\.name))
    }
}
