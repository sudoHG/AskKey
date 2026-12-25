import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What confirms a version whose answer was lost, and what a stop or another Mac's change in between leaves.
extension SyncUnconfirmedTests {
    /// A of two Macs has a credential whose edit CloudKit saved without A's hearing of it.
    private func lost(rotating: Bool = false) async throws -> (macs: [Mac], log: SyncSendLog, itemID: SyncID, digest: SyncDigest) {
        let macs = try await library("A", "B"), a = macs[0]
        try a.create(Self.one)
        try await assertSame(macs)
        let log = try await a.logged(), itemID = try a.item(Self.one)
        try a.change(Self.one, to: "synthetic-second")
        a.transport.failNext(.send, with: .other, after: 1)
        try await a.send()
        XCTAssertEqual(log.items, [[.item(itemID)]])
        if rotating { try await macs[1].rotate() }
        let digest = try await onServer(itemID, for: a)?.digest
        XCTAssertNotNil(try digest.flatMap { try a.vault.syncBuiltVersion(itemID: itemID, digest: $0) })
        return (macs, log, itemID, try XCTUnwrap(digest))
    }

    // MARK: Answers

    /// The record with the version's digest is the answer, whichever call returns it: a fetch, a save that meets it, or a
    /// read by name. Nothing new is made. Under an older epoch than the newest it is listed, because another Mac may not
    /// have that one's key later.
    func testTheRecordIsTheAnswer() async throws {
        for (way, rotates) in [("fetch", false), ("fetch", true), ("save", false), ("save", true), ("read", false), ("read", true)] {
            try await startOver()
            let (macs, log, itemID, digest) = try await lost(rotating: rotates), a = macs[0], b = macs[1], what = "\(way), rotates: \(rotates)"
            log.clear()
            if way != "fetch" {
                server.withhold(from: "A") { $0 == SyncRecordName.item(itemID).text }
                try await a.coordinator.refresh()
                XCTAssertEqual(try a.vault.syncBuiltVersions().count, 1, what)
            }
            if way == "read" {
                server.release(to: "A")
                // Something else was there once, for all that A knows.
                let other = try b.version(itemID, [(b, 9)], content: Mac.content(Self.one))
                try a.vault.store.writeSyncTables { tables in
                    var item = try XCTUnwrap(tables.itemRecord(itemID))
                    item.payload.server = SyncServerRecord(SyncInboundItem(version: other, wrapEpoch: 1, systemFields: Data()))
                    try tables.save(item)
                }
            }
            if way == "fetch" { try await a.coordinator.refresh() } else { try await a.send() }
            XCTAssertTrue(try a.vault.syncBuiltVersions().isEmpty, what)
            XCTAssertEqual(log.reads, way == "read" ? [.item(itemID)] : [], what)
            XCTAssertEqual(log.items, way == "save" ? [[.item(itemID)]] : [], what)
            let after = try await onServer(itemID, for: a)?.digest
            XCTAssertEqual(after, digest, what)
            XCTAssertEqual(try a.vault.syncItemsNotWrapped(under: rotates ? 2 : 1), rotates ? [itemID] : [], what)
            server.release(to: "A")
            try await assertSame(macs, ["\(Self.one) = synthetic-second, ask"], what)
        }
    }

    /// CloudKit loses the record that holds the version nobody heard of. What the person did next is a new record then, and so
    /// is the version itself.
    func testARecordThatIsGoneAfterALostAnswer() async throws {
        for hides in [false, true] {
            try await startOver()
            let (macs, _, itemID, _) = try await lost(), a = macs[0]
            server.deleteRecord(named: SyncRecordName.item(itemID).text, in: Mac.libraryID)
            if hides { try a.set(Self.one, .hidden) }
            try await assertSame(macs, ["\(Self.one) = synthetic-second, \(hides ? "hidden" : "ask")"])
        }
    }

    /// A deleted the credential for good and never heard whether CloudKit has that. It has, and another Mac has written over
    /// it. A drops that version, because the credential is gone here, and has nothing left to send: its own deletion lies
    /// below it, and CloudKit has had it.
    func testADeletionThatAnotherMacHasReplaced() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        try a.create(Self.one)
        try await assertSame(macs)
        let log = try await a.logged(), itemID = try a.item(Self.one)
        try a.delete(Self.one)
        a.transport.failNext(.send, with: .other, after: 1)
        try await a.send()
        XCTAssertFalse(try a.isIdle)
        let deletion = try XCTUnwrap(try a.vault.syncBuiltVersions().first).version()
        let next = try c.version(itemID, [(a, deletion.vector.counter(for: a.identity.deviceID)), (c, 9)], content: Mac.content(Self.one))
        insert(try await c.sealed(next))
        log.clear()
        for _ in 0..<2 {
            try await a.sync()
            XCTAssertTrue(try a.isIdle)
            XCTAssertEqual(try a.vault.syncTombstonesOwed(), [])
            XCTAssertEqual(log.items, [])
            try await a.relaunch()
        }
        XCTAssertEqual(try a.shown, [])
        try await b.sync()
        XCTAssertEqual(try b.shown, ["\(Self.one) = synthetic-value, ask"])
        let digest = try await onServer(itemID, for: b)?.digest
        XCTAssertEqual(digest, next.digest)
    }

    /// CloudKit refuses the new content for its size, each time. A Hide and a deletion pass it, and so does an edit that is
    /// small enough: only the content that was refused stays here, and the status says so.
    func testWhatFollowsARefusedVersion() async throws {
        for step in ["hide", "delete", "edit"] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            try a.create(Self.one, permission: .allowed)
            try await assertSame(macs)
            let log = try await a.logged(), transport = a.transport!
            log.onSend { batch in
                if batch.saves.contains(where: { $0.body.count > 900_000 }) { transport.failNext(.send, with: .tooLarge) }
            }
            try a.change(Self.one, to: large())
            try await a.send()
            var status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), [.refused], step)
            switch step {
            case "hide": try a.set(Self.one, .hidden)
            case "delete": try a.delete(Self.one)
            default: try a.change(Self.one, to: "m")
            }
            try await a.send()
            try await b.coordinator.refresh()
            let expected = ["hide": ["\(Self.one) = synthetic-value, hidden"], "delete": [], "edit": ["\(Self.one) = m, allowed"]]
            XCTAssertEqual(try b.shown, expected[step], step)
            status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), step == "hide" ? [.refused] : [], step)
            XCTAssertEqual(try a.isIdle, step != "hide", step)
            guard step == "hide" else { continue }
            XCTAssertEqual(try a.shown, ["\(Self.one) = \(large()), hidden"])
            try a.change(Self.one, to: "m")
            try await assertSame(macs, ["\(Self.one) = m, hidden"])
        }
    }

    // MARK: Another Mac's change

    /// What B does while A has not heard what became of its version.
    private enum Other: CaseIterable {
        /// CloudKit never had A's version, and has B's.
        case instead
        /// B changes the credential without having seen A's version, which CloudKit has.
        case beside
        /// B changes A's version, which A replaces without having seen that.
        case over
    }

    /// B changes the credential too, and A has gone on over a version that nobody confirmed. It is one conflict, whatever
    /// became of that version, and nothing of B's is replaced. What A did last is A's side. A Hide holds on both Macs until
    /// it is decided, and after.
    func testAConflictOverAReplacedVersion() async throws {
        for (other, hides) in Other.allCases.flatMap({ [($0, false), ($0, true)] }) {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1], what = "\(other), hides: \(hides)"
            try a.create(Self.one)
            try await assertSame(macs)
            let itemID = try a.item(Self.one)
            try a.change(Self.one, to: "synthetic-second")
            a.transport.failNext(.send, with: .other, after: other == .instead ? 0 : 1)
            try await a.send()
            if other == .beside { server.withhold(from: "B") { $0 == SyncRecordName.item(itemID).text } }
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.shown, ["\(Self.one) = \(other == .over ? "synthetic-second" : "synthetic-value"), ask"], what)
            try b.change(Self.one, to: "synthetic-b")
            if other != .beside { try await b.send() }
            if hides { try a.set(Self.one, .hidden) } else { try a.change(Self.one, to: "synthetic-third") }
            try await a.send()
            server.release(to: "B")
            try await assertConflict(on: itemID, macs, what)
            if hides {
                for mac in macs { XCTAssertTrue(try mac.shown[0].hasSuffix("hidden"), "\(mac.name) \(what)") }
            }
            try a.decide(.keepThisMacs)
            try await assertSame(macs, ["\(Self.one) = \(hides ? "synthetic-second, hidden" : "synthetic-third, ask")"], what)
        }
    }

    // MARK: Stops

    /// A with changes over versions that CloudKit has or not, and that nobody heard of, one of them in an asset: each step is
    /// made good after a stop.
    private func interrupted(isSaved: Bool) async throws -> [Mac] {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["hide", "gone", "asset"] { try a.create("SYNTHETIC-\(name)", permission: .allowed) }
        try a.create("SYNTHETIC-unhide", permission: .hidden)
        try await assertSame(macs)
        for name in ["hide", "gone"] { try a.change("SYNTHETIC-\(name)", to: "synthetic-second") }
        try a.set("SYNTHETIC-unhide", .allowed)
        try a.change("SYNTHETIC-asset", to: large())
        // The batch of the small ones, and the asset's. No head goes between them within the minute of the last one.
        for _ in 0..<2 { a.transport.failNext(.send, with: .other, after: isSaved ? 200 : 0) }
        try await a.send()
        XCTAssertEqual(try a.vault.syncBuiltVersions().count { $0.handedOver == true }, 4)
        try a.set("SYNTHETIC-hide", .hidden)
        try a.set("SYNTHETIC-unhide", .hidden)
        try a.delete("SYNTHETIC-gone")
        try a.change("SYNTHETIC-asset", to: large("y"))
        try a.set("SYNTHETIC-asset", .hidden)
        a.clock.advance(by: 60)
        return macs
    }

    /// After every third commit, from the one that `first` names, so that no test takes long.
    private func stopAfterCommits(isSaved: Bool, from first: Int) async throws {
        let expected = ["SYNTHETIC-asset = \(large("y")), hidden", "SYNTHETIC-hide = synthetic-second, hidden",
                        "SYNTHETIC-unhide = synthetic-value, hidden"]
        let undisturbed = try await interrupted(isSaved: isSaved), counting = SyncCommitObserver()
        try undisturbed[0].observe(counting)
        try await undisturbed[0].send()
        try undisturbed[0].stopObserving(counting)
        XCTAssertGreaterThan(counting.count, 10)
        try await assertSame(undisturbed, expected)
        for last in stride(from: first, to: counting.count, by: 3) {
            try await startOver()
            let macs = try await interrupted(isSaved: isSaved), a = macs[0], observer = SyncCommitObserver(allowing: last)
            try a.observe(observer)
            do { try await a.send() } catch {}
            try a.stopObserving(observer)
            try await a.relaunch()
            try await assertSame(macs, expected, "saved: \(isSaved), stopped after \(last) commits")
        }
    }

    func testAStopAfterAnyCommitOverLostVersions() async throws { try await stopAfterCommits(isSaved: false, from: 0) }
    func testAStopAfterAnyCommitOverLostVersionsShiftedByOne() async throws { try await stopAfterCommits(isSaved: false, from: 1) }
    func testAStopAfterAnyCommitOverLostVersionsShiftedByTwo() async throws { try await stopAfterCommits(isSaved: false, from: 2) }
    func testAStopAfterAnyCommitOverSavedVersions() async throws { try await stopAfterCommits(isSaved: true, from: 0) }
    func testAStopAfterAnyCommitOverSavedVersionsShiftedByOne() async throws { try await stopAfterCommits(isSaved: true, from: 1) }
    func testAStopAfterAnyCommitOverSavedVersionsShiftedByTwo() async throws { try await stopAfterCommits(isSaved: true, from: 2) }
}
