import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// An item that no statement explains, as a removed Mac that is still signed in to the account can save it (credential-sync
/// spec → Receiving, step 4.1). Synthetic values only.
extension SyncPipelineTests {
    /// `mac`'s version of the item, under an epoch that no statement starts.
    private func beyond(_ mac: Mac, _ id: SyncID, _ counter: UInt64 = 7) async throws -> SyncFetchedRecord {
        var record = try await mac.item(id, [(mac, counter)], "SYNTHETIC-ONE", "synthetic-removed")
        record.epoch = 9
        return record
    }

    /// The person sees that one could not be opened, and B's change waits for them. After Ignore… it is saved over that
    /// copy, but not over another one, which needs its own Ignore…. A statement whose predecessor nobody has, which the
    /// removed Mac can save as well, changes nothing about that.
    func testAnItemThatNothingExplainsIsCountedIgnoredAndSavedOver() async throws {
        for isBesideStray in [false, true] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            let id = try a.create("SYNTHETIC-ONE"), name = SyncRecordName.item(id)
            try await assertSame(macs)
            try await a.remove(c.admission)
            try await assertSame([a, b])
            if isBesideStray { for stray in try await strays(1, by: c) { insert(stray) } }

            insert(try await beyond(c, id))
            try b.change("SYNTHETIC-ONE", to: "synthetic-b")
            for copy in 1...2 {
                for _ in 0..<2 {
                    try await b.sync()
                    let status = try await b.status, mayStillGrow = try await b.pass.mayStillGrow
                    XCTAssertEqual(mayStillGrow, isBesideStray)
                    XCTAssertEqual([status.setAsideCount, status.undecidedCount], [1, 0], "copy \(copy)")
                    XCTAssertEqual(status.notSynced.map(\.value), [.awaitsDecision])
                    XCTAssertEqual(try b.stagedItems.last, name.text)
                    XCTAssertEqual(try record(name).epoch, 9, "not replaced")
                }
                XCTAssertEqual(try b.vault.ignoreSyncSetAsideRecords(using: .accepted), [name.text])
                if copy == 1 { insert(try await beyond(c, id, 8)) }
            }
            try await b.sync()
            XCTAssertEqual(try b.stagedItems, [])
            XCTAssertEqual(try b.setAside, [])
            XCTAssertTrue(try b.isIdle)
            let saved = try await onServer(id, for: b)
            XCTAssertEqual(saved?.writerAdmission, try b.admission)
            try await assertSame([a, b], ["SYNTHETIC-ONE = synthetic-b, ask"])
        }
    }

    private func failingCopy() async throws -> (Mac, Mac, SyncID) {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let id = try a.create("SYNTHETIC-ONE")
        try await assertSame(macs)
        try await a.remove(c.admission)
        try await assertSame([a, b])
        try b.fail(id)
        try a.change("SYNTHETIC-ONE", to: "synthetic-a")
        try await a.sync()
        return (b, c, id)
    }

    /// An earlier copy of the record fails here. Once the later one is ignored, both go, and so does the count of the failures, so
    /// that this Mac's change can be sent.
    func testAnIgnoredItemEndsTheFailuresOfItsEarlierCopy() async throws {
        let (b, c, id) = try await failingCopy(), name = SyncRecordName.item(id).text
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [name: 1])
        insert(try await beyond(c, id))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [name: 2])
        XCTAssertEqual(try b.setAside, [name])
        XCTAssertEqual(try b.vault.ignoreSyncSetAsideRecords(using: .accepted), [name])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.stagedItems, [])
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)

        try b.repair(id)
        try b.change("SYNTHETIC-ONE", to: "synthetic-b")
        try await b.sync()
        XCTAssertTrue(try b.isIdle)
        let saved = try await onServer(id, for: b)
        XCTAssertEqual(saved?.writerAdmission, try b.admission)
    }

    /// An ignored later copy ends an earlier failure in the same pass, before the retry limit.
    func testAnIgnoredItemEndsAFailureInTheSamePass() async throws {
        let (b, c, id) = try await failingCopy(), name = SyncRecordName.item(id).text
        server.withhold(from: "B") { $0 == name }
        let current = try record(SyncRecordName.item(id)), unknown = try await beyond(c, id)
        try stage([current, unknown], on: b)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [name: 1])
        XCTAssertEqual(try b.setAside, [name])
        XCTAssertEqual(try b.vault.ignoreSyncSetAsideRecords(using: .accepted), [name])

        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncApplyFailures(), [:])
        XCTAssertEqual(try b.stagedItems, [])
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
    }

    /// Its statement comes after all: the item applies, and nothing is set aside any more.
    func testAnItemWhoseStatementComesLateApplies() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], id = Mac.id("late")
        let rotation = try await a.rotate(), epoch = try await a.pass.chain.state.newestEpoch
        server.withhold(from: "B") { $0 == rotation.recordName.text }
        insert(try await a.item(id, [(a, 1)], "SYNTHETIC-LATE", epoch: epoch))
        for _ in 0..<2 {
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.setAside, [SyncRecordName.item(id).text])
            XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(id).text])
            let isApplied = await b.coordinator.isApplied
            XCTAssertTrue(isApplied)
        }
        // A marker that says the same already is not written again.
        try b.write(#"CREATE TRIGGER "synthetic" BEFORE INSERT ON "sync_set_aside" BEGIN SELECT RAISE(ABORT, 'synthetic'); END"#)
        try await b.coordinator.refresh()
        try b.write(#"DROP TRIGGER "synthetic""#)
        server.release(to: "B")
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-LATE = synthetic-value, ask"])
        XCTAssertEqual(try b.setAside, [])
        XCTAssertEqual(try b.stagedItems, [])
    }

    /// After an incomplete fetch, while this Mac is frozen and at an open fork, more of the chain or the person's choice may
    /// explain it: it only waits.
    func testAnItemThatMayStillBeExplainedIsNotSetAside() async throws {
        for what in ["incomplete", "frozen", "fork"] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            let id = Mac.id("item"), name = SyncRecordName.item(id).text
            insert(try await beyond(a, id))
            switch what {
            case "frozen": insert(try await a.head(at: 1, digest: Mac.digest("other")))
            case "fork":
                server.ignoresChangeTags = true
                let hold = a.transport.holdNext(.send, at: .request)
                async let first = a.rotate()
                await hold.reached()
                _ = try await b.rotate()
                await hold.release()
                _ = try await first
            default: c.transport.failNext(.fetch, with: .other, after: 1)
            }
            try? await c.coordinator.refresh()
            let isFrozen = await c.coordinator.isFrozen
            XCTAssertEqual(isFrozen, what != "incomplete")
            XCTAssertEqual(try c.stagedItems, [name], what)
            XCTAssertEqual(try c.setAside, [], what)
            let waiting = try await c.status.undecidedCount
            XCTAssertEqual(waiting, 1, what)

            if what == "frozen" { insert(try await a.head()) }
            if what == "fork" {
                let forks = try await c.coordinator.openForks
                try await c.coordinator.choose(try XCTUnwrap(forks.first?.branches.first), using: .accepted)
            }
            try await c.coordinator.refresh()
            let undecided = try await c.status.undecidedCount
            XCTAssertEqual(undecided, 0, what)
            XCTAssertEqual(try c.stagedItems, [name], what)
            XCTAssertEqual(try c.setAside, [name], what)
        }
    }

    /// Ignore… also takes a marker that does not open. That one says nothing of the record, so the next send reads the
    /// record first, which needs Ignore… once more.
    func testAMarkerThatDoesNotOpenIsIgnoredOnlyOnceTheRecordIsRead() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        let id = try a.create("SYNTHETIC-ONE"), name = SyncRecordName.item(id)
        try await assertSame(macs)
        var closed = try record(name)
        closed.body = Data(count: 64)
        insert(closed)
        try b.change("SYNTHETIC-ONE", to: "synthetic-b")
        try await b.sync()
        XCTAssertEqual(try b.setAside, [name.text])
        try b.write(#"UPDATE "sync_set_aside" SET "sealed" = x'00'"#)
        XCTAssertEqual(try b.setAside, [])
        for _ in 0..<2 {
            let count = try await b.status.setAsideCount
            XCTAssertEqual(count, 1)
            XCTAssertEqual(try record(name).body, closed.body, "not replaced")
            XCTAssertEqual(try b.vault.ignoreSyncSetAsideRecords(using: .accepted), [name.text])
            try await b.sync()
        }
        XCTAssertEqual(try b.setAside, [])
        try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-b, ask"])
    }
}
