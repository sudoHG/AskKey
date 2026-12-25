import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Recovery envelopes on a chain with a fork, on a frozen Mac, in a newer format, and in rows that are damaged here.
extension SyncRecoveryEnvelopeTests {
    // MARK: Forks and freezes

    /// The person chooses this branch, and then the schedule fetches, which brings the Rotate that the choice owes.
    private func choose(_ statement: SyncStatement, on mac: Mac) async throws {
        let forks = try await mac.coordinator.openForks
        try await mac.coordinator.choose(try XCTUnwrap(forks.flatMap(\.branches).first { $0.child == statement.digest }), using: .accepted)
        try? await mac.coordinator.refresh()
    }

    /// A replaces the key while B rotates. Each keeps the envelope of its own branch, C that from before, and while the fork
    /// is open nobody deletes any. The choice brings every Mac the one of the branch it chose. On B's branch the first key is
    /// back, which A says is unsaved if nobody has seen it, whatever A has shown and confirmed since.
    func testAForkAndTheBranchThatIsChosen() async throws {
        for (takesReplace, isShown) in [(true, true), (false, true), (false, false)] {
            try await startOver()
            let what = "takes the Replace: \(takesReplace), the first key was shown: \(isShown)"
            let (macs, logs, set) = try await subject("A", "B", "C", isShown: isShown), (a, b, c) = (macs[0], macs[1], macs[2])
            let person = person(a), first = written, flow = try await person.begin(person.replacement)
            server.ignoresChangeTags = true
            let hold = a.transport.holdNext(.send, at: .request), task = Task { await person.proceed(flow) }
            await hold.reached()
            let ofB = try await b.rotate()
            await hold.release()
            await task.value
            server.ignoresChangeTags = false
            await person.confirm(flow)
            XCTAssertEqual(flow.phase, .ended(.done))
            let ofA = try await a.pass.chain.tip, sides = [try envelope(of: ofA), try envelope(of: ofB)], before = try envelope(of: set)
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            for (mac, own) in zip(macs, sides + [before]) {
                let freeze = try await mac.status.freeze
                XCTAssertEqual(freeze, .fork)
                XCTAssertEqual(try mac.keptEnvelope, own.body, mac.name)
                XCTAssertEqual(Set(try mac.stagedEnvelopes), Set(sides.map(\.name)).subtracting([own.name]), mac.name)
                XCTAssertEqual(try mac.setAside, [])
            }
            XCTAssertEqual(logs.map(deletions), [[], [], []])
            XCTAssertEqual(envelopes.count, 3)

            let chosen = takesReplace ? ofA : ofB
            try await choose(chosen, on: c)
            for mac in [a, b] { try await choose(chosen, on: mac) }
            for mac in macs { try await mac.sync() }
            for mac in macs {
                XCTAssertEqual(try mac.keptEnvelope, try envelope(of: chosen).body, mac.name)
                XCTAssertEqual(try mac.stagedEnvelopes, [], mac.name)
            }
            let key = try await person.key()
            XCTAssertEqual(key.statement, takesReplace ? ofA.digest : set.digest, what)
            XCTAssertEqual(key.isUnsaved, !takesReplace && !isShown, what)
            try await assertRecovery(macs, what, opening: takesReplace ? nil : first)
            // What A has shown last opens no more than what its own branch had: whoever makes the choice has to say so (T16c).
            let shown = try opened(by: XCTUnwrap(written))
            XCTAssertNotEqual(written, first, what)
            XCTAssertEqual(shown?.envelopeDigest, ofA.recoveryEnvelope, what)
        }
    }

    /// While it may have been removed, a Mac deletes nothing. It still takes the current one that its path names.
    func testAFrozenMacDeletesNothing() async throws {
        let (macs, logs, set) = try await subject("A", "B"), a = macs[0], rotate = try await macs[1].rotate()
        insert(try await macs[1].head(1_000_000, at: 9, digest: Mac.digest("other")))
        for _ in 0..<2 { try await a.sync() }
        let freeze = try await a.status.freeze
        XCTAssertEqual(freeze, .ahead)
        XCTAssertEqual(try a.keptEnvelope, try envelope(of: rotate).body)
        XCTAssertEqual(deletions(logs[0]), [])
        XCTAssertEqual(envelopes.count, 2)
        insert(try await macs[1].head())
        try await a.sync()
        XCTAssertEqual(deletions(logs[0]), [[try name(set)]])
        try await assertRecovery(macs)
    }

    // MARK: Newer formats

    /// What only an update reads stays staged, and holds nothing back. Here it is a copy of the current one.
    func testANewerFormatStaysStaged() async throws {
        let (macs, logs, set) = try await subject("A", "B"), (a, b) = (macs[0], macs[1]), whole = try envelope(of: set)
        var newer = whole
        newer.formatVersion = 2
        insert(newer)
        try await a.sync()
        XCTAssertEqual(try a.stagedEnvelopes, [whole.name])
        XCTAssertEqual(try a.keptEnvelope, whole.body)
        XCTAssertEqual(try a.setAside, [])
        let isApplied = await a.coordinator.isApplied
        XCTAssertTrue(isApplied)
        // It goes with the envelope itself.
        insert(whole)
        try await b.rotate()
        try await assertRecovery(macs)
        XCTAssertEqual(try a.stagedEnvelopes, [])
        XCTAssertEqual(deletions(logs[0]), [[try name(set)]])
    }

    func testTheEnvelopeOfAStatementInANewerFormatStaysStaged() async throws {
        let (macs, logs, set) = try await subject("A", "B"), (a, b) = (macs[0], macs[1]), whole = try envelope(of: set)
        let rotate = try await b.rotate(), statement = try record(rotate.recordName)
        var beyond = statement
        beyond.formatVersion = 2
        insert(beyond)
        insert(try await b.item(Mac.id("item"), [(b, 1)], Self.one))
        try await a.sync()
        let needsNewerVersion = try await a.pass.needsNewerVersion
        XCTAssertTrue(needsNewerVersion)
        XCTAssertEqual(try a.stagedEnvelopes, [try name(rotate).text])
        XCTAssertEqual(try a.keptEnvelope, whole.body)
        XCTAssertEqual(try a.credentials.count, 1)
        XCTAssertEqual(deletions(logs[0]), [])
        // As after an update.
        insert(statement)
        try await assertRecovery(macs)
        XCTAssertEqual(try a.stagedEnvelopes, [])
    }

    // MARK: Rows

    /// Several rows of one record wait: whole bytes count wherever they come from, and the last row says how the record is.
    func testTheLastRowDecides() async throws {
        for (rows, isGone) in [("wd", false), ("dw", false), ("w", true), ("ww", false)] {
            try await startOver()
            let macs = try await library("A", "B"), b = macs[1]
            server.withhold(from: b.name) { $0.hasPrefix("r_") }
            try await person(macs[0]).carryOut(person(macs[0]).creation)
            try await b.coordinator.refresh()
            var isThere = try await isInCloud(b)
            XCTAssertEqual(isThere, false, "it has not come yet")
            let whole = try envelope(of: try await b.pass.chain.tip)
            try stage(rows.map { $0 == "w" ? whole : damaged(whole) }, deletions: isGone ? [whole.name] : [], on: b)
            try await b.coordinator.refresh()
            let isWhole = rows.hasSuffix("w") && !isGone
            isThere = try await isInCloud(b)
            XCTAssertEqual(isThere, isWhole, rows)
            XCTAssertEqual(try b.keptEnvelope, whole.body, rows)
            XCTAssertEqual(try b.setAside, isWhole || isGone ? [] : [whole.name], rows)
            let count = try await b.status.repairCount
            XCTAssertEqual(count, isGone ? 1 : 0, rows)
            // CloudKit had it all the time.
            server.release(to: b.name)
            insert(whole)
            try await assertRecovery(macs, rows)
        }
    }

    /// Rows of its own state that do not open here. Each says the safe thing, and stops nothing.
    func testStateRowsThatDoNotOpen() async throws {
        func damage(_ key: SyncStateKey, on mac: Mac) throws {
            try mac.write(#"UPDATE "sync_state" SET "sealed" = x'00' WHERE "key" = ?"#, [key.rawValue])
        }
        let (macs, logs, set) = try await subject("A", "B"), (a, b) = (macs[0], macs[1])
        // The kept bytes: the envelope does not count as saved, and what it replaced stays until the next one.
        try await b.rotate()
        try await a.coordinator.refresh()
        try damage(.recoveryEnvelope, on: a)
        try await a.sync()
        var isThere = try await isInCloud(a)
        XCTAssertEqual(isThere, false)
        XCTAssertEqual(deletions(logs[0]), [])
        let rotate = try await b.rotate()
        try await a.sync()
        XCTAssertEqual(try a.keptEnvelope, try envelope(of: rotate).body)
        XCTAssertEqual(deletions(logs[0]).map(\.count), [2])
        XCTAssertEqual(deletions(logs[0]).first?.first, try name(set))
        try await assertRecovery(macs)

        // What is gone: it is only deleted once more.
        try damage(.goneRecoveryEnvelopes, on: a)
        try await a.sync()
        XCTAssertEqual(deletions(logs[0]).map(\.count), [2, 2])
        try await assertRecovery(macs)
        XCTAssertEqual(deletions(logs[0]).count, 2)

        // What needs repair: it may have said that the current one is missing, as here, so that is saved again.
        server.deleteRecord(named: try name(rotate).text, in: Mac.libraryID)
        try await a.coordinator.refresh()
        try damage(.repairs, on: a)
        isThere = try await isInCloud(a)
        XCTAssertEqual(isThere, false)
        try await a.sync()
        XCTAssertEqual(saves(logs[0]), [try name(rotate)])
        isThere = try await isInCloud(a)
        XCTAssertEqual(isThere, true)
        try await assertRecovery(macs)
        XCTAssertEqual(deletions(logs[0]).count, 2)

        // What is unsaved: on the Mac that set the key, any may be. Only a key that is confirmed ends that.
        try await person(a).leaveUnsaved(person(a).replacement)
        try await b.coordinator.refresh()
        for mac in macs {
            try mac.vault.store.writeSyncTables { try $0.setState(.pendingRecoveryKey, Data()) }
            try damage(.pendingRecoveryKey, on: mac)
            let key = try await person(mac).key()
            XCTAssertEqual(key.isUnsaved, mac === a, mac.name)
        }
        try await person(a).carryOut(person(a).replacement)
        let key = try await person(a).key()
        XCTAssertFalse(key.isUnsaved)
        try await assertRecovery(macs)
    }

    /// The commit that takes the rows fails, as with a full disk: they stay, and nothing else of the fetch is held back.
    func testAFailedCommitHoldsNothingBack() async throws {
        let macs = try await library("A", "B"), b = macs[1]
        try await person(macs[0]).carryOut(person(macs[0]).creation)
        insert(try await macs[0].item(Mac.id("item"), [(macs[0], 1)], Self.one))
        try b.write("""
            CREATE TRIGGER "synthetic" BEFORE INSERT ON "sync_state" WHEN NEW."key" = 'recovery-envelope'
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        try await b.coordinator.refresh()
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.credentials.count, 1)
        XCTAssertEqual(try b.stagedEnvelopes.count, 1)
        XCTAssertNil(try b.keptEnvelope)
        let isThere = try await isInCloud(b)
        XCTAssertEqual(isThere, false)
        try b.write(#"DROP TRIGGER "synthetic""#)
        try await assertRecovery(macs)
        XCTAssertNotNil(try b.keptEnvelope)
    }
}
