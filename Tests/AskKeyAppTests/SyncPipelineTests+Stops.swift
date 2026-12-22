import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A pass that stops anywhere, and what always fails.
extension SyncPipelineTests {
    /// B's library before a fetch that brings C's Remove with a bit of everything: two credentials of C's to withdraw and
    /// a version that covers one of them, an edit that meets this Mac's own unsent one, a rename that swaps two names, a branch
    /// before its original, a collision, a deletion, a record that does not open, a new credential under the new epoch,
    /// and one there that replaces a version C could read.
    func eventful(budget: Int = SyncStagedRow.budget) async throws -> Mac {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        insert(try await c.item(Mac.id("removed"), [(c, 1)], "SYNTHETIC-REMOVED", permission: .allowed))
        insert(try await c.item(Mac.id("withdrawn"), [(c, 1)], "SYNTHETIC-WITHDRAWN"))
        for name in ["edit", "swap 1", "swap 2", "gone", "replaced"] {
            insert(try await a.item(Mac.id(name), [(a, 1)], "SYNTHETIC-\(name)"))
        }
        try await b.coordinator.refresh()
        try b.edit(Mac.id("edit"), "SYNTHETIC-edit", "synthetic-local")

        insert(try await a.item(Mac.id("edit"), [(a, 2)], "SYNTHETIC-edit", "synthetic-remote", permission: .hidden))
        insert(try await a.item(Mac.id("swap 1"), [(a, 2)], "SYNTHETIC-swap 2", "synthetic-1"))
        insert(try await a.item(Mac.id("swap 2"), [(a, 2)], "SYNTHETIC-swap 1", "synthetic-2"))
        insert(try await a.item(Mac.id("collision"), [(a, 1)], "SYNTHETIC-gone"))
        insert(try await a.item(Mac.id("z origin"), [(a, 1)], "SYNTHETIC-ORIGIN"))
        insert(try await a.sealed(try a.version(Mac.id("a branch"), [(a, 2)], kind: .branch, origin: Mac.id("z origin"),
                                                content: Mac.content("SYNTHETIC-ORIGIN", "synthetic-branch"))))
        server.deleteRecord(named: SyncRecordName.item(Mac.id("gone")).text, in: Mac.libraryID)
        var bad = try await a.item(Mac.id("bad"), [(a, 1)], "SYNTHETIC-BAD")
        bad.body = Data(count: 64)
        insert(bad)
        insert(try await a.item(Mac.id("removed"), [(c, 1), (a, 9)], "SYNTHETIC-REMOVED", "synthetic-covering"))
        try await a.remove(c.admission)
        insert(try await a.item(Mac.id("later"), [(a, 1)], "SYNTHETIC-LATER", epoch: 2))
        insert(try await a.item(Mac.id("replaced"), [(a, 2)], "SYNTHETIC-renamed", epoch: 2))
        b.budget = budget
        return b
    }

    /// Where a pass over all of `eventful` ends, however often it was stopped.
    var settledState: [String] {
        let exposed: [String] = ["ORIGIN", "REMOVED", "WITHDRAWN", "edit", "gone", "gone", "renamed", "swap 1", "swap 2"]
        let conflicts: [SyncID] = [Mac.id("edit"), Mac.id("z origin")]
        var state: [String] = ["position 3", "applied true",
                               "credential SYNTHETIC-LATER = synthetic-value, ask",
                               "credential SYNTHETIC-ORIGIN = synthetic-value, ask",
                               "credential SYNTHETIC-REMOVED = synthetic-covering, ask",
                               "credential SYNTHETIC-WITHDRAWN = synthetic-value, hidden",
                               "credential SYNTHETIC-edit = synthetic-local, hidden",
                               "credential SYNTHETIC-gone = synthetic-value, ask",
                               "credential SYNTHETIC-renamed = synthetic-value, ask",
                               "credential SYNTHETIC-swap 1 = synthetic-2, ask",
                               "credential SYNTHETIC-swap 2 = synthetic-1, ask"]
        state.append("hold \(Mac.id("withdrawn")) withdrawn true")
        state += conflicts.map { "conflict \($0) edit ready true" }.sorted()
        state.append("collision \(Mac.id("collision"))")
        state.append("set aside " + SyncRecordName.item(Mac.id("bad")).text)
        state += exposed.map { "exposed SYNTHETIC-" + $0 }
        state.append("built branch")
        return state
    }

    /// The pass stops after each of its commits in turn, as a crash would stop it, and a new coordinator on the same
    /// library ends where an undisturbed one does.
    func testAStopAfterAnyCommitEndsInTheSameState() async throws { try await stopAfterCommits(from: 0) }
    func testAStopAfterAnyOtherCommitEndsInTheSameState() async throws { try await stopAfterCommits(from: 1) }

    /// Every other commit, from the `first`: one test may not take too long.
    private func stopAfterCommits(from first: Int) async throws {
        let undisturbed = try await eventful(), counting = SyncCommitObserver()
        try undisturbed.observe(counting)
        try await undisturbed.coordinator.refresh()
        try undisturbed.stopObserving(counting)
        let state = try await undisturbed.state
        XCTAssertEqual(state, settledState)
        XCTAssertGreaterThan(counting.count, 15)
        for allowed in stride(from: first, to: counting.count, by: 2) {
            try await startOver()
            let b = try await eventful(), stop = SyncCommitObserver(allowing: allowed)
            try b.observe(stop)
            var isReported = true
            do {
                try await b.coordinator.refresh()
                // The last commits are those of the branch, whose failure is no failure of the fetch.
                isReported = try await b.coordinator.items.get().buildFailure != nil
            } catch {}
            XCTAssertTrue(isReported, "stopped after \(allowed) commits")
            XCTAssertEqual(stop.count, allowed)
            try b.stopObserving(stop)
            try await b.relaunch()
            try await b.coordinator.refresh()
            let state = try await b.state
            XCTAssertEqual(state, settledState, "stopped after \(allowed) commits")
        }
    }

    /// How many commits a refresh with nothing to fetch makes before its items: those of the fetch and the chain.
    private func commitsBeforeItems(_ mac: SyncTestMac) async throws -> Int {
        let counting = SyncCommitObserver()
        try mac.observe(counting)
        try await mac.coordinator.refresh()
        try mac.stopObserving(counting)
        return counting.count
    }

    /// The gate closes once the first of two arrivals has committed, or the binding ends with it: the second is not
    /// applied, both rows stay, and the next pass finishes both. So does the gate that closes after the second: their
    /// rows are not let go of any more.
    func testAnAuthorityThatEndsInTheMiddleOfABatchLeavesTheRestStaged() async throws {
        let first = "SYNTHETIC-first = synthetic-value, ask", second = "SYNTHETIC-second = synthetic-value, ask"
        for (endsBinding, applies) in [(false, 1), (false, 2), (true, 1)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            let before = try await commitsBeforeItems(b)
            for name in ["first", "second"] { insert(try await a.item(Mac.id(name), [(a, 1)], "SYNTHETIC-\(name)")) }
            let access = b.vault.deviceAccess
            // The page's own commit comes with this fetch.
            let observer = SyncCommitObserver { if !endsBinding, $0 == before + 1 + applies { access.invalidateAccount() } }
            try b.observe(observer)
            if endsBinding {
                try b.write("""
                    CREATE TRIGGER "synthetic" AFTER INSERT ON "sync_records" BEGIN DELETE FROM "sync_state" WHERE "key" = 'binding'; END
                    """)
            }
            await assertThrows(SyncTransportError.stalePermit) { try await b.coordinator.refresh() }
            XCTAssertEqual(try b.credentials, applies == 1 ? [first] : [first, second], "ends binding: \(endsBinding)")
            XCTAssertEqual(try b.stagedItems.count, 2)
            XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
            var isApplied = await b.coordinator.isApplied
            XCTAssertFalse(isApplied)
            guard !endsBinding else { continue }
            try b.stopObserving(observer)
            b.openGate()
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, [first, second])
            isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied)
            XCTAssertEqual(try b.stagedItems, [])
        }
    }

    /// A local change holds the agent's exclusive change while it asks for the gate. The pass takes the two in the same
    /// order, so neither waits for the other.
    func testAPassAndALocalChangeDoNotWaitForEachOther() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        let wasPaused = try b.vault.agentAccessGate.beginExclusiveChange()
        let pass = Task { try await b.coordinator.refresh() }
        while try b.stagedItems.isEmpty { await Task.yield() }
        for _ in 0..<2_000 {
            b.vault.deviceAccess.serialized {}
            await Task.yield()
        }
        XCTAssertEqual(try b.credentials, [])
        b.vault.agentAccessGate.endExclusiveChange(paused: wasPaused)
        try await pass.value
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
    }

    /// One record fails in every pass, the others apply. After the third pass in a row it no longer keeps the fetch from
    /// being applied, but it is still offered, nothing is sent over it, and it applies once it can.
    func testARecordThatAlwaysFailsStopsOnlyItself() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let bad = Mac.id("bad"), name = SyncRecordName.item(bad).text
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"))
        try await b.coordinator.refresh()
        try b.edit(bad, "SYNTHETIC-BAD", "synthetic-local")
        let context = try await b.buildContext
        try b.vault.buildSyncVersions(context)
        XCTAssertEqual(try b.vault.syncSendsDue().count, 1)

        try b.fail(bad)
        insert(try await a.item(bad, [(a, 2)], "SYNTHETIC-BAD", "synthetic-remote"))
        insert(try await a.item(Mac.id("good"), [(a, 1)], "SYNTHETIC-GOOD"))
        for count in 1...4 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncApplyFailures(), [name: count])
            XCTAssertEqual(try b.stagedItems, [name])
            let isApplied = await b.coordinator.isApplied
            XCTAssertEqual(isApplied, count >= 3, "pass \(count)")
            XCTAssertEqual(try b.vault.syncSendsDue(), [], "pass \(count)")
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-BAD = synthetic-local, ask", "SYNTHETIC-GOOD = synthetic-value, ask"])
            // The count is stored, so a relaunch does not start it over.
            if count == 2 { try await b.relaunch() }
        }
        // A later copy that fails too takes the earlier one's row: it is kept by rule.
        insert(try await a.item(bad, [(a, 3)], "SYNTHETIC-BAD", "synthetic-third"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems, [name])
        try b.repair(bad)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncConflicts().map(\.itemID), [bad])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
    }

    /// Two new records claim one name, and the winner fails, however often: the loser stays held, and the winner has the
    /// name once it applies.
    func testTheLoserOfANameNeverTakesItFromAWinnerThatFailed() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], winner = Mac.id("a winner"), loser = Mac.id("b loser")
        try b.fail(winner)
        insert(try await a.item(winner, [(a, 1)], "SYNTHETIC-ONE", "synthetic-winner"))
        insert(try await a.item(loser, [(a, 1)], "SYNTHETIC-ONE", "synthetic-loser"))
        for _ in 0..<4 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials, [])
            XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [loser])
        }
        try b.repair(winner)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-winner, ask"])
        XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [loser])
    }

    /// Three passes in a row: one in which the record applies starts the count over, and two copies that fail in one pass
    /// count once.
    func testAFailureCountEndsWhenTheRecordIsDecided() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("item"), name = SyncRecordName.item(id).text
        for value in ["synthetic-1", "synthetic-2"] {
            insert(try await a.item(id, [(a, value == "synthetic-1" ? 1 : 2)], "SYNTHETIC-ONE", value))
            try b.fail(id)
            try stage([try await a.item(id, [(a, 9)], "SYNTHETIC-ONE", "synthetic-other")], on: b)
            try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, [name])
            for count in 1...2 {
                try await b.coordinator.refresh()
                XCTAssertEqual(try b.vault.syncApplyFailures(), [name: count])
            }
            try b.repair(id)
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = \(value), ask"])
        }
    }

    /// Nothing can be written: that is no fault of any record, also when there is only one. The pass ends with the
    /// storage's error and counts nothing, and once the storage works again everything applies.
    func testAStorageThatFailsCountsAgainstNoRecord() async throws {
        for names in [["only"], ["first", "second", "third"]] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            let before = try await commitsBeforeItems(b)
            var records = [SyncFetchedRecord]()
            for name in names { records.append(try await a.item(Mac.id(name), [(a, 1)], "SYNTHETIC-\(name)")) }
            try stage(records, on: b)
            for _ in 0..<4 {
                let stop = SyncCommitObserver(allowing: before)
                try b.observe(stop)
                await assertThrows(SyncCommitObserver.Refused()) { try await b.coordinator.refresh() }
                try b.stopObserving(stop)
                let isComplete = await b.coordinator.isComplete, isApplied = await b.coordinator.isApplied
                XCTAssertTrue(isComplete)
                XCTAssertFalse(isApplied)
                XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
                XCTAssertEqual(try b.stagedItems.count, names.count)
            }
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.credentials.count, names.count)
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied)
        }
    }

    /// A staged row that is damaged itself fails like any record that does, and stops nothing else.
    func testADamagedRowStopsOnlyItself() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], bad = Mac.id("bad"), name = SyncRecordName.item(bad).text
        try stage([try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"), try await a.item(Mac.id("good"), [(a, 1)], "SYNTHETIC-GOOD")], on: b)
        try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, [name])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-GOOD = synthetic-value, ask"])
        XCTAssertEqual(try b.vault.syncApplyFailures(), [name: 1])
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-BAD"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials.count, 2)
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
    }

    /// A set-aside marker that is damaged itself is written anew when its record is set aside again, and stops no pass.
    func testADamagedMarkerIsReplaced() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var bad = try await a.item(Mac.id("bad"), [(a, 1)], "SYNTHETIC-BAD")
        bad.body = nil
        insert(bad)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), [bad.name])
        try b.write(#"UPDATE "sync_set_aside" SET "sealed" = x'00'"#)
        insert(bad)
        insert(try await a.item(Mac.id("good"), [(a, 1)], "SYNTHETIC-GOOD"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncSetAsideRecords().map(\.recordName), [bad.name])
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-GOOD = synthetic-value, ask"])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
    }

    /// A version offered again from this Mac's own rows has no staged row. When it fails, that is reported, and the fetch
    /// is applied all the same.
    func testAFailedOfferIsReportedAndKeepsNothingFromBeingApplied() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], holder = Mac.id("a holder"), loser = Mac.id("b loser")
        insert(try await a.item(holder, [(a, 1)], "SYNTHETIC-ONE"))
        insert(try await a.item(loser, [(a, 1)], "SYNTHETIC-ONE"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncCollisions().map(\.itemID), [loser])
        insert(try await a.item(holder, [(a, 2)], "SYNTHETIC-TWO"))
        try b.fail(loser)
        try await b.coordinator.refresh()
        var failed = try await b.coordinator.items.get().failedOffers
        XCTAssertEqual(failed, 1)
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        try b.repair(loser)
        try await b.coordinator.refresh()
        failed = try await b.coordinator.items.get().failedOffers
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, ask", "SYNTHETIC-TWO = synthetic-value, ask"])
    }
}
