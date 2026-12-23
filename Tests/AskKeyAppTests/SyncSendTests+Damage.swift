import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// One item that fails, one row that does not open and one read that ends early stop nothing else (credential-sync spec →
/// Sending; Local storage).
extension SyncSendTests {
    private func damageQueue(_ mac: Mac, _ itemID: SyncID) throws {
        try mac.write(#"UPDATE "sync_outbound" SET "sealed" = x'00' WHERE "record_name" = ?"#, [SyncRecordName.item(itemID).text])
    }

    /// The status says that a version cannot be built, and the next cycle tries it again.
    func testAnItemThatCannotBeBuiltStopsNothingElse() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["BAD", "GOOD"] { try a.create("SYNTHETIC-\(name)") }
        try await assertSame(macs)
        let log = try await a.logged(), bad = try a.item("SYNTHETIC-BAD"), good = try name(a, "SYNTHETIC-GOOD")
        try a.change("SYNTHETIC-BAD", to: "synthetic-second")
        try a.change("SYNTHETIC-GOOD", to: "synthetic-second")
        let sealed = try a.damage(bad)
        try await a.sync()
        XCTAssertEqual(log.items, [[good]])
        var status = try await a.status
        XCTAssertTrue(status.isBuildFailing)
        XCTAssertEqual(status.waitingCount, 1)
        try a.restore(bad, sealed)
        try await a.send()
        status = try await a.status
        XCTAssertFalse(status.isBuildFailing)
        XCTAssertEqual(log.items, [[good], [.item(bad)]])
        try await assertSame(macs, ["SYNTHETIC-BAD = synthetic-second, ask", "SYNTHETIC-GOOD = synthetic-second, ask"])
    }

    /// A version that cannot be sealed, alone in its batch, rests, and those after it go.
    func testAVersionThatCannotBeSealedHoldsNothingUp() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        let bad = try a.create("SYNTHETIC-BAD"), good = try a.create("SYNTHETIC-GOOD", large())
        try a.create("SYNTHETIC-OTHER", large() + large())
        // Its row is damaged after the queue was read.
        a.clock.onNow { [vault = a.vault] in
            guard (try? vault.syncBuiltVersions().count) == 3 else { return }
            try? vault.store.db.write {
                try $0.execute(sql: #"UPDATE "sync_outbound" SET "sealed" = x'00' WHERE "record_name" = ?"#,
                               arguments: [SyncRecordName.item(bad).text])
            }
        }
        try await a.send()
        a.clock.onNow(nil)
        XCTAssertEqual(log.items, [[.item(good)], [try name(a, "SYNTHETIC-OTHER")]])
    }

    /// Rows of the queue that do not open are counted, and the others go: a change, and a version that is built.
    func testARowOfTheQueueThatDoesNotOpenIsCounted() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let log = try await a.logged(), built = try a.create("SYNTHETIC-BUILT")
        a.transport.failNext(.send, with: .timedOut)
        try await a.send()
        let change = try a.create("SYNTHETIC-CHANGE"), good = try a.create("SYNTHETIC-GOOD")
        for id in [built, change] { try damageQueue(a, id) }
        log.clear()
        for _ in 0..<2 { try await a.sync() }
        XCTAssertEqual(log.items, [[.item(good)]])
        let status = try await a.status
        XCTAssertEqual([status.unreadableSendCount, status.waitingCount], [2, 0])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-GOOD = synthetic-value, ask"])
    }

    /// The version that a save meets is a new Mac's, which this one has not heard of. The fetch that follows says who it is,
    /// so its version is not taken for a stranger's.
    func testAVersionOfAMacThatIsNewHereIsUnderstood() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = try a.create("SYNTHETIC-ONE")
        try await assertSame(macs)
        let c = try mac("C")
        try await b.add(c)
        try await b.send()
        try await c.join(addedBy: b)
        try c.change("SYNTHETIC-ONE", to: "synthetic-c")
        try await c.sync()
        // Its last fetch is from before all that.
        try a.change("SYNTHETIC-ONE", to: "synthetic-a")
        try await a.send()
        XCTAssertEqual(try a.setAside, [])
        XCTAssertEqual(try a.vault.syncConflicts().map(\.itemID), [id])
        XCTAssertEqual(try a.vault.syncConflicts().map(\.otherWriter), [c.identity.deviceID])
        try await assertConflict(on: id, [a, b, c])
        try c.decide(.keepThisMacs)
        try await assertSame([a, b, c], ["SYNTHETIC-ONE = synthetic-c, ask"])
    }

    /// The fetch after a conflict ends early. What the server returned is stored, so the next one takes it in, and nothing goes
    /// before.
    func testAFetchThatFailsAfterAConflictLosesNothing() async throws {
        for error in [SyncTransportError.timedOut, .networkUnavailable, .zoneMissing] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = try a.create("SYNTHETIC-ONE")
            try await assertSame(macs)
            let log = try await a.logged()
            try b.change("SYNTHETIC-ONE", to: "synthetic-b")
            try await b.sync()
            let written = try await onServer(id, for: b)
            try a.change("SYNTHETIC-ONE", to: "synthetic-a")
            a.transport.failNext(.fetch, with: error)
            await assertThrows(error) { try await a.send() }
            XCTAssertEqual(log.items, [[.item(id)]], "\(error)")
            try await assertNothingGoes(a, log, "\(error)")
            var there = try await onServer(id, for: b)
            XCTAssertEqual(there, written)
            a.clock.advance(by: 30)
            try await a.sync()
            there = try await onServer(id, for: b)
            XCTAssertEqual(there, written)
            try await assertConflict(on: id, macs, "\(error)")
        }
    }

    /// CloudKit may have a version that got no answer, so a Mac that leaves then could read it, and its values are listed.
    func testAValueWithoutAnAnswerIsListedAtADeparture() async throws {
        for isSaved in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            _ = try await a.logged()
            try a.create("SYNTHETIC-SENT")
            a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
            try await a.send()
            try a.create("SYNTHETIC-UNSENT")
            try await a.remove(c.admission)
            XCTAssertEqual(try a.vault.syncCredentialsToChange().flatMap(\.entries).map(\.name), ["SYNTHETIC-SENT"], "saved: \(isSaved)")
            try await assertSame([a, b])
        }
    }
}
