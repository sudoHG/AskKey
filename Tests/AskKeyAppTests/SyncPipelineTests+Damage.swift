import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A row of this Mac's own sync records that no longer opens, as damage on disk leaves it, concerns its item alone,
/// and the pass names it.
extension SyncPipelineTests {
    private func unreadable(_ mac: Mac) async throws -> [SyncUnreadableRecord] { try await mac.coordinator.items.get().unreadable }

    /// What arrives for the damaged row fails in every pass and counts as kept after the third in a row; everything else
    /// applies from the first. Put right, the row takes what waited.
    func testAnItemWhoseOwnRowIsDamagedStopsOnlyItself() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let bad = Mac.id("bad"), conflict = Mac.id("conflict"), name = SyncRecordName.item(bad).text
        for (id, credential) in [(bad, "SYNTHETIC-BAD"), (conflict, "SYNTHETIC-CONFLICT")] {
            insert(try await a.item(id, [(a, 1)], credential))
        }
        try await b.coordinator.refresh()
        try b.edit(conflict, "SYNTHETIC-CONFLICT", "synthetic-local")
        let badID = try b.credentialID(bad), sealed = try b.damage(bad)
        XCTAssertNotNil(badID)

        insert(try await a.item(bad, [(a, 2)], "SYNTHETIC-BAD", "synthetic-remote"))
        insert(try await a.item(conflict, [(a, 2)], "SYNTHETIC-CONFLICT", "synthetic-remote"))
        insert(try await a.item(Mac.id("good"), [(a, 1)], "SYNTHETIC-GOOD"))
        // Another item meets the damaged one's name, which its credential still holds.
        insert(try await a.item(Mac.id("namesake"), [(a, 1)], "SYNTHETIC-BAD"))
        let others: [String] = ["SYNTHETIC-CONFLICT = synthetic-local, ask", "SYNTHETIC-GOOD = synthetic-value, ask"]
        for count in 1...4 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncApplyFailures(), [name: count])
            XCTAssertEqual(try b.stagedItems, [name])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-BAD = synthetic-value, ask"] + others)
            let isApplied = await b.coordinator.isApplied, named = try await unreadable(b)
            XCTAssertEqual(isApplied, count >= 3, "pass \(count)")
            XCTAssertEqual(named, [SyncUnreadableRecord(itemID: bad, credentialID: badID)])
            XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [Mac.id("namesake")])
            XCTAssertEqual(try b.vault.syncBuiltVersions().map { try $0.version().originID }, count >= 3 ? [conflict] : [], "pass \(count)")
        }
        let failure = try await b.coordinator.items.get().buildFailure
        XCTAssertNil(failure)

        try b.restore(bad, sealed)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-BAD = synthetic-remote, ask"] + others)
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        let named = try await unreadable(b)
        XCTAssertEqual(named, [])
    }

    /// A record that fails keeps every held name where it is, in case it is the one that name belongs to. One whose own row
    /// does not open claims no name, nor does a branch of its item, so a name that became free goes to its loser.
    func testADamagedItemHoldsBackNoFreedName() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let bad = Mac.id("bad"), holder = Mac.id("a holder"), loser = Mac.id("b loser"), branch = Mac.id("branch")
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"))
        insert(try await a.item(holder, [(a, 1)], "SYNTHETIC-ONE"))
        insert(try await a.item(loser, [(a, 1)], "SYNTHETIC-ONE", "synthetic-loser"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [loser])
        _ = try b.damage(bad)
        insert(try await a.item(bad, [(a, 2)], "SYNTHETIC-BAD", "synthetic-remote"))
        insert(try await a.sealed(try a.version(branch, [(a, 3)], kind: .branch, origin: bad, content: Mac.content("SYNTHETIC-BAD"))))
        insert(try await a.item(holder, [(a, 2)], "SYNTHETIC-TWO"))
        try await b.coordinator.refresh()
        XCTAssertEqual(Set(try b.vault.syncApplyFailures().keys), Set([bad, branch].map { SyncRecordName.item($0).text }))
        XCTAssertEqual(try b.vault.syncCollisions(), [])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-BAD = synthetic-value, ask", "SYNTHETIC-ONE = synthetic-loser, ask",
                                           "SYNTHETIC-TWO = synthetic-value, ask"])
    }

    /// A Remove withdraws every version of the removed Mac's that this Mac can still read as such, and records what it
    /// exposed. Nothing says who wrote the version of a credential whose row does not open, so that one is not withdrawn: it
    /// keeps the permission stored in its own row, and the pass names it.
    func testARemoveWithdrawsEverythingButTheDamagedItem() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], bad = Mac.id("bad")
        for name in ["first", "bad", "second"] {
            insert(try await c.item(Mac.id(name), [(c, 1)], "SYNTHETIC-\(name)", permission: .allowed))
        }
        try await b.coordinator.refresh()
        let badID = try b.credentialID(bad)
        _ = try b.damage(bad)
        try await a.remove(c.admission)
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertEqual(Set(try b.vault.syncHolds().map(\.itemID)), [Mac.id("first"), Mac.id("second")])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-bad = synthetic-value, allowed", "SYNTHETIC-first = synthetic-value, hidden",
                                               "SYNTHETIC-second = synthetic-value, hidden"])
            XCTAssertEqual(try b.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name).sorted(),
                           ["SYNTHETIC-first", "SYNTHETIC-second"])
            let named = try await unreadable(b), tip = try await b.pass.chain.state.digest, isApplied = await b.coordinator.isApplied
            XCTAssertEqual(named, [SyncUnreadableRecord(itemID: bad, credentialID: badID)])
            XCTAssertEqual(try b.vault.syncBinding()?.departuresSettled, tip.rawValue)
            XCTAssertTrue(isApplied)
        }
    }

    /// Nor do a damaged branch and a damaged group stop anything: the branch's original, another group, a new credential
    /// and a departure go on beside them.
    func testADamagedBranchAndADamagedGroupStopNoOtherItem() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let origin = Mac.id("origin"), branch = Mac.id("branch"), group = Mac.id("group"), other = Mac.id("other group")
        func named(_ name: String) -> Data { Data(#"{"name":"\#(name)","present":true}"#.utf8) }
        insert(try await a.item(origin, [(a, 1)], "SYNTHETIC-ORIGIN"))
        insert(try await a.sealed(try a.version(branch, [(a, 2)], kind: .branch, origin: origin,
                                                content: Mac.content("SYNTHETIC-ORIGIN", "synthetic-branch", permission: .hidden))))
        insert(try await a.sealed(try a.version(group, [(a, 1)], kind: .group, content: named("SYNTHETIC-GROUP"))))
        insert(try await a.sealed(try a.version(other, [(a, 1)], kind: .group, content: named("SYNTHETIC-OTHER"))))
        insert(try await c.item(Mac.id("removed"), [(c, 1)], "SYNTHETIC-REMOVED"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [origin])
        for item in [branch, group] { _ = try b.damage(item) }

        try await a.remove(c.admission)
        insert(try await a.item(origin, [(a, 3)], "SYNTHETIC-ORIGIN", "synthetic-second"))
        insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW"))
        insert(try await a.sealed(try a.version(other, [(a, 2)], kind: .group, content: named("SYNTHETIC-RENAMED"))))
        try await b.coordinator.refresh()
        // The branch still restricts its original: the original's own row says so.
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic-value, ask", "SYNTHETIC-ORIGIN = synthetic-second, hidden",
                                           "SYNTHETIC-REMOVED = synthetic-value, hidden"])
        XCTAssertEqual(try b.vault.listCredentialGroups(), ["SYNTHETIC-GROUP", "SYNTHETIC-RENAMED"])
        XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), [Mac.id("removed")])
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        let isApplied = await b.coordinator.isApplied, damaged = try await unreadable(b)
        let failure = try await b.coordinator.items.get().buildFailure
        XCTAssertTrue(isApplied)
        XCTAssertNil(failure)
        XCTAssertEqual(Set(damaged.map(\.itemID)), [branch, group])
        XCTAssertEqual(damaged.map(\.credentialID), [nil, nil])
    }

    /// The last copy of a record says whether its pass failed. A copy that is processed after one that fails ends the
    /// failure, and one between two that fail starts the count over and does not hide the second; a copy that only stays
    /// by rule before one that fails leaves the count alone, so that record is kept by rule after the third pass too.
    func testAFailureAfterADecidedCopyCounts() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], id = Mac.id("item")
        let name = SyncRecordName.item(id).text
        func damageStaged(_ copy: Int) throws {
            try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "sequence" = (SELECT "sequence" FROM "sync_inbound" WHERE "record_name" = ? ORDER BY "sequence" LIMIT 1 OFFSET ?)"#,
                        [name, copy])
        }
        let copies: [SyncFetchedRecord] = [try await a.item(id, [(a, 1)], "SYNTHETIC-ONE", "synthetic-1"),
                                           try await a.item(id, [(a, 2)], "SYNTHETIC-ONE", "synthetic-2"),
                                           try await a.item(id, [(a, 3)], "SYNTHETIC-ONE", "synthetic-3")]
        try stage(copies, on: b)
        for copy in [0, 2] { try damageStaged(copy) }
        for count in 1...3 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncApplyFailures(), [name: count])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-2, ask"])
            XCTAssertEqual(try b.stagedItems, [name])
            let isApplied = await b.coordinator.isApplied
            XCTAssertEqual(isApplied, count >= 3, "pass \(count)")
        }
        let later: [SyncFetchedRecord] = [try await a.item(id, [(a, 4)], "SYNTHETIC-ONE", "synthetic-4"),
                                          try await a.item(id, [(a, 5)], "SYNTHETIC-ONE", "synthetic-5")]
        try stage(later, on: b)
        try damageStaged(2)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [name: 1], "the count starts over")
        try stage([later[1]], on: b)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-5, ask"])
        let isDecided = await b.coordinator.isApplied
        XCTAssertTrue(isDecided)

        // C left, so its version waits for the Rotate, and the copy after it is damaged.
        try stage([try await c.item(id, [(a, 5), (c, 1)], "SYNTHETIC-ONE", "synthetic-c"), copies[2]], on: b)
        try damageStaged(1)
        let grant = try await c.grant(.leave(.leaveSync))
        try await c.coordinator.append(approvedBy: grant) { _ in SyncChainDraft(body: .leave(.leaveSync, finalHead: nil)) }
        for count in 1...3 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncApplyFailures(), [name: count])
            XCTAssertEqual(try b.stagedItems.count, count >= 3 ? 1 : 2)
            let isApplied = await b.coordinator.isApplied
            XCTAssertEqual(isApplied, count >= 3, "pass \(count)")
        }
    }
}
