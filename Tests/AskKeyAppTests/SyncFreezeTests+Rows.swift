import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Rows that do not open, and statements that do not fit into one window: neither stops the pass, and neither decides
/// anything too early.
extension SyncFreezeTests {
    private final class Damage: @unchecked Sendable {
        private let lock = NSLock()
        private var isOn = true
        var isDue: Bool { lock.withLock { isOn } }
        func end() { lock.withLock { isOn = false } }
    }

    /// Until the damage ends, each fetch of `mac` leaves every staged statement damaged on disk.
    @discardableResult
    private func damageStatements(on mac: Mac) async throws -> Damage {
        let vault = mac.vault, damage = Damage()
        try await mac.relaunch(over: { base in
            SyncObservedReads(base: base, then: {
                guard damage.isDue else { return }
                _ = try? vault.store.db.write {
                    try $0.execute(sql: #"UPDATE "sync_inbound" SET "sealed" = x'00' WHERE substr("record_name", 1, 2) = 's_'"#)
                }
            })
        })
        return damage
    }

    private func stagedStatements(_ mac: Mac) throws -> [String] {
        try mac.vault.syncStagedRows(binding: XCTUnwrap(mac.vault.syncBinding()?.id)).map(\.name).filter { $0.hasPrefix("s_") }
    }

    /// The one pass that a refresh makes with windows of a row each, or of all of them.
    private static let budgets = [SyncStagedRow.budget, 1]

    // MARK: Staged statements

    /// B has a Rotate and an Add whose rows do not open, and what was written under the new epoch.
    private func damaged(budget: Int = SyncStagedRow.budget) async throws -> (a: Mac, b: Mac, rotation: SyncStatement) {
        let (a, b) = try await pair()
        b.budget = budget
        try await damageStatements(on: b)
        let rotation = try await a.rotate()
        try await a.add(try mac("D"))
        insert(try await a.item(Mac.id("item"), [(a, 2)], "SYNTHETIC-ONE", "synthetic-edit", permission: .allowed, epoch: 2))
        insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW"))
        return (a, b, rotation)
    }

    /// Without an answer from its own storage, a Mac counts as frozen.
    func testAMacThatCannotReadItsBindingIsFrozen() async throws {
        let (_, b) = try await pair()
        try b.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = 'binding'"#)
        let isFrozen = await b.coordinator.isFrozen
        XCTAssertTrue(isFrozen)
    }

    /// The server is asked for them by name, and the same refresh applies what depends on them.
    func testADamagedStatementIsReadAgainByName() async throws {
        for budget in Self.budgets {
            try await startOver()
            let (a, b, _) = try await damaged(budget: budget)
            try await b.coordinator.refresh()
            let tips = [try await a.pass.chain.tip, try await b.pass.chain.tip], isApplied = await b.coordinator.isApplied
            XCTAssertEqual(tips[0], tips[1])
            XCTAssertTrue(isApplied)
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic-value, ask", "SYNTHETIC-ONE = synthetic-edit, allowed"])
            XCTAssertEqual(try stagedStatements(b), [])
            try await assertFreeze(nil, on: b)
        }
    }

    /// Until the server has answered, B does not know its chain: the read is not complete, what may depend on the
    /// statements stays staged and is not set aside, and a head beyond the chain is explained by them. The rest applies.
    func testUntilTheServerAnswersADamagedStatementTheChainIsNotCurrent() async throws {
        for hasIt in [true, false] {
            try await startOver()
            let (a, b, rotation) = try await damaged()
            insert(try await a.head(at: rotation.position, digest: rotation.digest, epoch: 1))
            for _ in 0..<2 {
                b.transport.failNext(.fetchRecords, with: .other)
                await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
                let pass = try await b.pass, isComplete = await b.coordinator.isComplete, isApplied = await b.coordinator.isApplied
                XCTAssertEqual(pass.damaged.count, 2)
                XCTAssertFalse(pass.isCurrent(afterCompleteFetch: true, for: 1))
                XCTAssertFalse(isComplete)
                XCTAssertFalse(isApplied)
                XCTAssertEqual(pass.evidence, [try a.admission: .ahead])
                try await assertFreeze(nil, on: b)
                XCTAssertEqual(try b.credentials, ["SYNTHETIC-NEW = synthetic-value, ask", "SYNTHETIC-ONE = synthetic-value, allowed"])
                XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(Mac.id("item")).text])
                XCTAssertEqual(try b.setAside, [])
                XCTAssertEqual(try stagedStatements(b).count, 2)
                try await b.relaunch()
            }
            // An answer without them is one too: nothing is left to wait for, and what the head says counts.
            if !hasIt { server.withhold(from: "B") { $0.hasPrefix("s_") } }
            try await b.coordinator.refresh()
            try await assertFreeze(hasIt ? nil : .ahead, on: b)
            XCTAssertEqual(try stagedStatements(b), [])
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied || !hasIt)
            XCTAssertEqual(try b.credentials.last, "SYNTHETIC-ONE = " + (hasIt ? "synthetic-edit, allowed" : "synthetic-value, ask"))
            server.release(to: "B")
            if !hasIt { server.records(in: Mac.libraryID).filter { $0.name.hasPrefix("s_") }.forEach(insert) }
            try await b.coordinator.refresh()
            try await assertFreeze(nil, on: b)
            XCTAssertEqual(try b.credentials.last, "SYNTHETIC-ONE = synthetic-edit, allowed")
        }
    }

    /// Nothing can be asked for under a name that no statement has, so such a row goes.
    func testADamagedRowUnderNoStatementsNameGoes() async throws {
        let (a, b) = try await pair()
        var record = try record(try await a.rotate().recordName)
        record.name = "s_synthetic"
        try stage([record], on: b)
        try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00'"#)
        b.transport.failNext(.fetchRecords, with: .other)
        try await b.coordinator.refresh()
        XCTAssertEqual(try stagedStatements(b), [])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
    }

    /// A stop anywhere leaves the damaged rows or what the server had in their place, never neither.
    func testAStopWhileStatementsAreReadAgain() async throws {
        try await stopEverywhere({ try await self.damaged().b }, atLeast: 8) { b, message in
            let binding = try XCTUnwrap(b.vault.syncBinding()?.id), stored = try b.vault.syncChainRows(binding: binding).chain.count
            if try !b.stagedItems.isEmpty { XCTAssertEqual(try stored - 2 + self.stagedStatements(b).count, 2, message) }
        }
    }

    /// A row that does not open may be the Add, so a Mac that joins knows nothing then. Its next scan stages it anew.
    func testADamagedStatementOnlyDelaysAJoin() async throws {
        let macs = try await library("A", "B"), a = macs[0], c = try mac("C")
        try await a.add(c)
        try c.begin()
        let damage = try await damageStatements(on: c)
        let join = { try await c.coordinator.join(transcript: Mac.transcript("C"), addedBy: a.card) }
        await assertThrows(SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue), join)
        damage.end()
        let answer = try await join()
        XCTAssertEqual(answer, .joined)
    }

    // MARK: Held versions

    /// Every held row of B is damaged: a version of a Mac that left, a name collision and a newer format. The pass goes on
    /// without them. What the leaver's final head brings later does not make its version count, because the digest is
    /// readable, and one that arrives again is held anew.
    func testDamagedHeldRowsStopNothingAndStayExcluded() async throws {
        for arrivesAgain in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            let late = try c.version(Mac.id("late"), [(c, 1)], content: Mac.content("SYNTHETIC-LATE"))
            let final = try await c.signedHead(3, listing: [late.listing]), sealed = try await c.sealed(final)
            try await c.leave(naming: final)
            try await a.coordinator.refresh()
            try await a.rotate()
            insert(try await a.item(Mac.id("a one"), [(a, 1)], "SYNTHETIC-ONE"))
            insert(try await a.item(Mac.id("b one"), [(a, 1)], "SYNTHETIC-ONE", "synthetic-other"))
            insert(try await a.item(Mac.id("mine"), [(a, 1)], "SYNTHETIC-MINE"))
            let newer = try a.version(Mac.id("newer"), [(a, 1)], content: Data("{}".utf8), contentFormat: 2)
            for version in [late, newer] { insert(try await a.sealed(version)) }
            try await b.coordinator.refresh()
            let reasons = try b.vault.store.readSyncTables { Set(try $0.heldRows().map(\.reason)) }
            XCTAssertEqual(reasons, [.endedAdmission, .collision, .newerFormat])
            try b.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)

            insert(sealed)
            if arrivesAgain { insert(try await a.sealed(late)) }
            insert(try await a.item(Mac.id("new"), [(a, 1)], "SYNTHETIC-NEW"))
            try b.edit(Mac.id("mine"), "SYNTHETIC-MINE", "synthetic-local")
            for _ in 0..<2 {
                try await b.coordinator.refresh()
                XCTAssertEqual(try b.keptHead(final.memberAdmission), final)
                XCTAssertEqual(try b.credentials, ["SYNTHETIC-MINE = synthetic-local, ask", "SYNTHETIC-NEW = synthetic-value, ask",
                                                   "SYNTHETIC-ONE = synthetic-value, ask"])
                XCTAssertEqual(try b.vault.syncHolds().map(\.itemID), arrivesAgain ? [late.itemID] : [])
                XCTAssertEqual(try b.vault.syncHeldDigests(), [late.digest])
                let isApplied = await b.coordinator.isApplied, failure = try await b.coordinator.items.get().buildFailure
                XCTAssertTrue(isApplied)
                XCTAssertNil(failure)
                try await b.relaunch()
            }
            try await b.coordinator.refresh()
            let context = try await b.buildContext
            XCTAssertEqual(try b.vault.buildSyncVersions(context).map { try $0.version().itemID }, [Mac.id("mine")])
        }
    }

    /// The version that a Remove withdrew is still what the credential here has, so the next pass holds it anew, and the
    /// person can decide it. Until then the status names it.
    func testTheNextPassHoldsAWithdrawnVersionAnew() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], item = Mac.id("item")
        insert(try await c.item(item, [(c, 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await b.coordinator.refresh()
        try await a.remove(c.admission)
        try await b.coordinator.refresh()
        let holds = try b.vault.syncHolds().map(\.digest)
        XCTAssertEqual(holds.count, 1)
        try b.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)
        var unreadable = try await b.coordinator.status.unreadableHolds
        XCTAssertEqual(unreadable, [item])
        XCTAssertEqual(try b.vault.syncHolds(), SyncDecisionList(missingCount: 1))
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, hidden"])
        try await b.coordinator.refresh()
        unreadable = try await b.coordinator.status.unreadableHolds
        XCTAssertEqual(unreadable, [])
        XCTAssertEqual(try b.vault.syncHolds().map(\.digest), holds)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-value, hidden"])
    }

    /// The withdrawal makes no other held row anew, so one of a collision that does not open is no reason to repeat it: a
    /// pass does what it does without the row.
    func testACollisionWhoseRowDoesNotOpenIsNoReasonToWithdraw() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        for (name, counter) in [("item", UInt64(1)), ("clash", 2)] {
            insert(try await a.item(Mac.id(name), [(a, counter)], "SYNTHETIC-ONE"))
            try await b.coordinator.refresh()
        }
        XCTAssertEqual(try b.vault.syncCollisions().count, 1)
        func commits() async throws -> Int {
            let observer = SyncCommitObserver()
            try b.observe(observer)
            try await b.coordinator.refresh()
            try b.stopObserving(observer)
            return observer.count
        }
        try b.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)
        let withRow = try await commits()
        let unreadable = try await b.coordinator.status.unreadableHolds
        XCTAssertEqual(unreadable, [Mac.id("clash")])
        try b.write(#"DELETE FROM "sync_held""#)
        let without = try await commits()
        XCTAssertEqual(withRow, without)
    }

    // MARK: Windows

    /// Two children of one statement, each in a window of its own, and what follows from the first alone: that this Mac is
    /// gone, or that its own append is on the chain. The second makes a fork of them, so nothing ends, and nobody is told.
    func testOnlyTheLastWindowDecides() async throws {
        for budget in Self.budgets {
            for isRemoved in [true, false] {
                try await startOver()
                let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], d = try mac("D"), e = try mac("E")
                b.budget = budget
                try await b.relaunch()
                try await b.coordinator.refresh()
                let own = try b.admission, consent = try await b.consent(toAdd: e)
                let (other, first) = try await fork(a, { try await a.add(d) }, {
                    if isRemoved { return try await c.remove(own) }
                    b.transport.failNext(.send, with: .timedOut, after: 1)
                    await self.assertThrows(SyncTransportError.timedOut) { try await b.add(e, approvedBy: consent) }
                    return try SyncStatement(bytes: XCTUnwrap(b.stored))
                })
                // Only what is staged here, in this order.
                server.withhold(from: "B") { $0.hasPrefix("s_") }
                try stage([try record(first.recordName), try record(other.recordName)], on: b)
                try await b.coordinator.refresh()
                try await assertFreeze(.fork, on: b, "budget \(budget)")
                let pass = try await b.pass, settled = await b.coordinator.settled, forks = try await b.coordinator.openForks
                XCTAssertNil(pass.update.ended)
                XCTAssertEqual(try b.vault.syncBinding()?.hasEnded, false)
                XCTAssertNil(settled)
                XCTAssertEqual(try b.stored, isRemoved ? nil : first.bytes)
                XCTAssertEqual(consent.covers(first), !isRemoved)
                XCTAssertEqual(forks.map { $0.branches.map(\.child) }, [[first.digest, other.digest].sorted()])
                // Either can still be chosen, and only then does it count.
                try await choose(first, on: b)
                XCTAssertEqual(try b.vault.syncBinding()?.hasEnded, isRemoved)
                let ended = try await b.pass.update.ended
                XCTAssertEqual(ended, isRemoved ? .removed : nil)
            }
        }
    }

    /// Without the second child, the end that the first window finds does count.
    func testAnEndCountsAfterTheLastWindow() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        b.budget = 1
        try await b.relaunch()
        try await b.coordinator.refresh()
        try await a.remove(b.admission)
        try await a.add(try mac("D"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncBinding()?.state, .removed)
    }

    /// What never joins the chain is known as such in the windows after it too, in whatever order it came: after a choice,
    /// the other branch, whose Rotates also explain the epoch of its members' heads.
    func testWhatOneWindowRejectsTheNextOneRejects() async throws {
        for (budget, isReversed) in [(SyncStagedRow.budget, false), (1, false), (1, true)] {
            try await startOver()
            let fork = try await forked(), (b, c) = (fork.b, fork.c)
            try await b.add(try mac("F"))
            insert(try await b.head())
            c.budget = budget
            try await c.relaunch()
            try await c.coordinator.refresh()
            try await choose(fork.ofA, on: c)
            try await assertFreeze(nil, on: c, "though B's last head is above the branch's first statement")
            server.withhold(from: "C") { $0.hasPrefix("s_") }
            let theirs = [try await b.rotate(), try await b.rotate()]
            let order: [SyncStatement] = isReversed ? theirs.reversed() : theirs
            try stage(order.map { try record($0.recordName) }, on: c)
            insert(try await b.head())
            try await c.coordinator.refresh()
            let pass = try await c.pass
            XCTAssertFalse(pass.mayStillGrow, "budget \(budget), reversed \(isReversed)")
            XCTAssertTrue(pass.isCurrent(afterCompleteFetch: true, for: 1))
            XCTAssertEqual(pass.evidence, [:])
            try await assertFreeze(nil, on: c)
        }
    }
}
