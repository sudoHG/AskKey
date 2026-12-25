import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the stored rows say about epochs, and when a version that a final head names is processed.
extension SyncRotationTests {
    /// Something that names the first epoch, or hides which one it names, while the rest is under the second. `then` acts on
    /// the library as it stands under the second epoch, when B has the heads of all.
    private struct Trace {
        let name: String
        var expected: [UInt32] = [1, 2]
        var before: (Mac, Mac, Mac) async throws -> Void = { _, _, _ in }
        var then: (Mac, Mac, Mac) async throws -> Void = { _, _, _ in }
    }

    /// Every row that stands for a record in CloudKit, now or later, keeps its epoch in use, and one that does not say its
    /// epoch keeps them all. What came for nothing, or is not there any more, keeps none.
    func testEachTraceOfARecordKeepsItsEpoch() async throws {
        let item = Mac.id("item"), other = Mac.id("other"), name = "SYNTHETIC-ONE"
        func refused(_ record: SyncFetchedRecord, named name: String? = nil) -> SyncFetchedRecord {
            var record = record
            (record.name, record.body) = (name ?? record.name, Data(count: 64))
            return record
        }
        func newer(_ record: SyncFetchedRecord) -> SyncFetchedRecord {
            var record = record
            record.formatVersion = 2
            return record
        }
        let traces = [
            Trace(name: "nothing", expected: [2]),
            Trace(name: "all under the second", expected: [2], then: { a, b, c in
                self.insert(try await a.item(item, [(a, 1)], name, epoch: 2))
                try await b.coordinator.refresh()
                self.insert(try await c.item(item, [(c, 1)], name, "synthetic-side", epoch: 2))
                self.insert(try await c.item(other, [(c, 1)], name, "synthetic-collision", epoch: 2))
            }),
            Trace(name: "the server's record", then: { a, b, _ in
                let older = try await a.item(item, [(a, 1)], name)
                self.insert(try await a.item(item, [(a, 2)], name, epoch: 2))
                try await b.coordinator.refresh()
                self.insert(older)
            }),
            Trace(name: "the applied version", before: { a, _, _ in
                self.insert(try await a.item(item, [(a, 1)], name))
            }, then: { _, _, c in
                self.insert(try await c.item(item, [(c, 1)], name, "synthetic-side", epoch: 2))
            }),
            Trace(name: "a conflict side", before: { a, b, c in
                self.insert(try await a.item(item, [(a, 1)], name))
                try await b.coordinator.refresh()
                self.insert(try await c.item(item, [(c, 1)], name, "synthetic-side"))
            }, then: { a, _, _ in
                self.insert(try await a.item(item, [(a, 2)], name, epoch: 2))
            }),
            Trace(name: "a collision", before: { a, b, c in
                self.insert(try await a.item(item, [(a, 1)], name))
                try await b.coordinator.refresh()
                self.insert(try await c.item(other, [(c, 1)], name, "synthetic-collision"))
            }, then: { a, _, _ in
                self.insert(try await a.item(item, [(a, 2)], name, epoch: 2))
            }),
            Trace(name: "a version built here", before: { _, b, _ in
                _ = try b.vault.createTextCredential(.init(name: name, value: "synthetic-local"), using: .accepted)
                _ = try b.vault.buildSyncVersions(try await b.buildContext)
                XCTAssertEqual(try b.vault.syncBuiltVersions().map(\.epoch), [1])
            }),
            // Built again under the second epoch, over one that CloudKit may have under the first.
            Trace(name: "a version sent without an answer", before: { _, b, _ in
                try b.create(name)
                _ = try b.vault.buildSyncVersions(try await b.buildContext)
                let queue = try b.vault.syncSendQueue(as: b.admission, under: 1)
                XCTAssertEqual(try b.vault.handOverSyncVersions(queue, under: 1, at: Date()).count, 1)
            }, then: { _, b, _ in
                try b.change(name, to: "synthetic-local")
                _ = try b.vault.buildSyncVersions(try await b.buildContext)
                XCTAssertEqual(try b.vault.syncBuiltVersions().map(\.epoch), [2, 2])
            }),
            Trace(name: "a head sent without an answer", then: { _, b, _ in
                let head = try await b.signedHead(1_000, epoch: 1)
                try b.vault.handOverSyncHead(head, binding: XCTUnwrap(b.vault.syncBinding()?.id))
            }),
            // As under an earlier admission of this Mac's.
            Trace(name: "another's head sent without an answer", expected: [2], then: { a, b, _ in
                let head = try await a.signedHead(1_000, epoch: 1)
                try b.vault.handOverSyncHead(head, binding: XCTUnwrap(b.vault.syncBinding()?.id))
            }),
            Trace(name: "a staged item", then: { a, _, _ in self.insert(newer(try await a.item(item, [(a, 1)], name))) }),
            Trace(name: "a staged head", then: { a, _, _ in self.insert(newer(try await a.head(epoch: 1))) }),
            Trace(name: "a staged item under the second", expected: [2], then: { a, _, _ in
                self.insert(newer(try await a.item(item, [(a, 1)], name, epoch: 2)))
            }),
            Trace(name: "an item set aside", then: { a, _, _ in self.insert(refused(try await a.item(item, [(a, 1)], name, epoch: 2))) }),
            Trace(name: "a head set aside", then: { a, _, _ in self.insert(refused(try await a.head())) }),
            Trace(name: "a record without a kind", then: { a, _, _ in self.insert(refused(try await a.head(), named: "synthetic")) }),
            Trace(name: "a damaged item", then: { a, b, _ in
                self.insert(try await a.item(item, [(a, 1)], name, epoch: 2))
                try await b.coordinator.refresh()
                _ = try b.damage(item)
            }),
            Trace(name: "a damaged hold", then: { a, b, c in
                self.insert(try await a.item(item, [(a, 1)], name, epoch: 2))
                self.insert(try await c.item(other, [(c, 1)], name, "synthetic-collision", epoch: 2))
                try await b.coordinator.refresh()
                try b.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)
            }),
            Trace(name: "a damaged change", then: { a, b, _ in
                self.insert(try await a.item(item, [(a, 1)], name, epoch: 2))
                try await b.coordinator.refresh()
                try b.edit(item, name, "synthetic-local")
                try b.write(#"UPDATE "sync_outbound" SET "sealed" = x'00'"#)
            }),
            Trace(name: "a damaged head", then: { a, b, _ in try b.damageHead(a.admission) }),
            Trace(name: "a member without a head", expected: [2], then: { a, _, _ in try await a.add(try self.mac("D")) })
        ]
        for trace in traces {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            try await trace.before(a, b, c)
            try await b.coordinator.refresh()
            try await a.rotate()
            for mac in macs { try await mac.coordinator.refresh() }
            for mac in macs { insert(try await mac.head()) }
            // Something that waits here keeps this Mac from retiring the first epoch (`SyncRetirementTests`), and names none.
            try b.create("SYNTHETIC-WAITING")
            try await b.coordinator.refresh()
            try await trace.then(a, b, c)
            try await b.coordinator.refresh()
            let inUse = try await epochsInUse(on: b)
            XCTAssertEqual(inUse, trace.expected, trace.name)
            // What an earlier library left counts for no other one. A new binding begins without staged rows, and without the
            // epochs of records that have no item row.
            let foreign = try b.vault.syncWrapEpochs(libraryID: Mac.id("other library"))
            let unrecorded = Set(try b.vault.store.readSyncTables { try $0.unrecordedEpochs() }.values)
            if !trace.name.contains("staged") { XCTAssertEqual(foreign.items.subtracting(unrecorded), [], trace.name) }
        }
        // A row that no pass has read yet.
        let a = macs[0], b = macs[1]
        insert(newer(try await a.item(item, [(a, 1)], name, epoch: 2)))
        try await b.coordinator.refresh()
        var inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [2])
        try b.write(#"UPDATE "sync_inbound" SET "sealed" = x'00'"#)
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2], "a damaged staged row")
    }

    /// A held version of a removed Mac keeps its epoch while the person may still keep it, and while its record is still in
    /// CloudKit.
    func testAHeldVersionKeepsItsEpochUntilItIsDecidedAndReplaced() async throws {
        for decidesFirst in [true, false] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], item = Mac.id("item")
            let sealed = try await c.item(item, [(c, 1)], "SYNTHETIC-ONE")
            try await a.remove(c.admission)
            for mac in [a, b] { try await mac.coordinator.refresh() }
            for mac in [a, b] { insert(try await mac.head()) }
            insert(sealed)
            try await b.coordinator.refresh()
            var inUse = try await epochsInUse(on: b)
            XCTAssertEqual(inUse, [1, 2])
            for decides in [decidesFirst, !decidesFirst] {
                XCTAssertEqual(inUse, [1, 2], "decided first: \(decidesFirst)")
                if decides {
                    let hold = try XCTUnwrap(b.vault.syncHolds().first)
                    try b.vault.decideSyncHolds([hold], choice: .discard, renameSuffix: { _, number in "\(number)" },
                                                using: .accepted)
                } else {
                    insert(try await a.item(item, [(a, 1)], "SYNTHETIC-ONE", epoch: 2))
                }
                try await b.coordinator.refresh()
                inUse = try await epochsInUse(on: b)
            }
            XCTAssertEqual(inUse, [2], "decided first: \(decidesFirst)")
        }
    }

    /// A version that would change nothing here if it came is processed, and no member misses it: one of a branch that is
    /// closed, one that the original of its branch covers, and one of a credential that was deleted here for good, unless
    /// that is not sent yet.
    func testAVersionThatWouldChangeNothingIsProcessed() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], admission = try c.admission
        func branch(_ name: String, _ counters: [(Mac, UInt64)], of origin: String, by mac: Mac) throws -> SyncItemVersion {
            try mac.version(Mac.id(name), counters, kind: .branch, origin: Mac.id(origin), content: Mac.content("SYNTHETIC-\(origin)", "synthetic-side"))
        }
        for name in ["covering", "deleted", "open", "unsent"] { insert(try await a.item(Mac.id(name), [(a, 4)], "SYNTHETIC-\(name)")) }
        let closing = try a.version(Mac.id("closing"), [(a, 4)], content: Mac.content("SYNTHETIC-closing"))
        insert(try await a.sealed(closing))
        let closed = try branch("x closed", [(a, 5)], of: "closing", by: a)
        insert(try await a.sealed(closed))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncConflicts().count, 1)
        insert(try await a.sealed(try a.version(closing.itemID, [(a, 6)], resolves: [closing.digest, closed.digest],
                                                content: Mac.content("SYNTHETIC-closing"))))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncConflicts().count, 0)
        insert(try await a.sealed(try a.version(Mac.id("deleted"), [(a, 5)], content: nil)))
        try await b.coordinator.refresh()
        for name in ["deleted", "unsent"] {
            let id = try XCTUnwrap(b.credentialID(Mac.id(name))), store = try b.vault.store
            if name == "unsent" { try b.vault.deleteTextCredential(id: id, expectedTag: XCTUnwrap(store.credentialRowTag(id: id)), using: .accepted) }
            try b.vault.permanentlyDeleteRecycledTextCredential(id: id, expectedTag: XCTUnwrap(store.credentialRowTag(id: id)), using: .accepted)
        }
        XCTAssertEqual(try b.credentials.count, 3)

        let processed = [
            try branch("x closed", [(a, 5), (c, 1)], of: "closing", by: c), try branch("x covered", [(a, 3)], of: "covering", by: a),
            try c.version(Mac.id("deleted"), [(a, 5), (c, 2)], content: Mac.content("SYNTHETIC-deleted", "synthetic-edit"))
        ]
        let missing = [
            try branch("x other", [(a, 4), (c, 3)], of: "open", by: c), try branch("x unknown", [(a, 3)], of: "nowhere", by: a),
            try c.version(Mac.id("open"), [(a, 4), (c, 4)], content: Mac.content("SYNTHETIC-open")),
            try c.version(Mac.id("unsent"), [(a, 4), (c, 5)], content: Mac.content("SYNTHETIC-unsent", "synthetic-edit"))
        ]
        func head(_ versions: [SyncItemVersion]) async throws -> SyncHead {
            let branches = versions.compactMap { version in
                version.originID.map { SyncHead.Branch(originID: $0, branchID: version.itemID) }
            }
            return try await c.signedHead(listing: versions.sorted { $0.itemID < $1.itemID }.map(\.listing),
                                          branches: branches.sorted { ($0.originID, $0.branchID) < ($1.originID, $1.branchID) })
        }
        for version in missing {
            let naming = try await head([version])
            XCTAssertTrue(try b.vault.syncAwaitsVersions(namedBy: naming), "\(version.itemID)")
        }
        let all = try await head(processed + missing)
        insert(try await c.sealed(all))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncMissingItems(listedBy: [admission]), [admission: Set(missing.map(\.itemID))])
        let final = try await head(processed)
        insert(try await c.sealed(final))
        let leave = try await c.leave(naming: final), before = try b.credentials
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [], on: b)
        // They come after all.
        for version in processed { insert(try await (version.writerAdmission == admission ? c : a).sealed(version)) }
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, before)
        XCTAssertEqual(try b.vault.syncConflicts().count, 0)
    }

    /// A version that this Mac built is here, though it never heard that CloudKit took it. A member that has it lists it,
    /// leaves and names it in its final head. Nothing is sent while the Leave is pending, so nothing else would tell.
    func testAVersionWhoseSaveWasNotAnsweredIsProcessed() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2], admission = try c.admission
        try await b.sync()
        b.leavesOutOwnSaves = true
        let item = try b.create("SYNTHETIC-ONE")
        b.transport.failNext(.send, with: .timedOut, after: 1)
        try await b.sync()
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"])
        let final = try await c.coordinator.makeHead()
        XCTAssertEqual(final.versions.map(\.itemID), [item])
        insert(try await c.sealed(final))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncBuiltVersions().map { try $0.version().itemID }, [item], "not confirmed")
        XCTAssertNotNil(try b.keptHead(admission))
        XCTAssertEqual(try b.vault.syncMissingItems(listedBy: [admission]), [:])
        let leave = try await c.leave(naming: final)
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [], on: b)
    }

    /// A record was set aside, and a good copy that came after it fails. The marker is still there, but it says nothing
    /// about that copy, so the version is not processed, also once the failures no longer keep a fetch from being applied.
    func testAVersionThatFailsAfterItsRecordWasSetAsideIsAwaited() async throws {
        let macs = try await library("A", "B", "C"), b = macs[1], c = macs[2]
        let version = try c.version(Mac.id("item"), [(c, 1)], content: Mac.content("SYNTHETIC-ONE")), good = try await c.sealed(version)
        var bad = good
        bad.body = Data(count: 64)
        insert(bad)
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.setAside, [bad.name])
        let final = try await c.signedHead(listing: [version.listing])
        for record in [good, try await c.sealed(final)] { insert(record) }
        let leave = try await c.leave(naming: final)
        try b.fail(version.itemID)
        for count in 1...4 {
            try await b.coordinator.refresh()
            let isApplied = await b.coordinator.isApplied
            XCTAssertEqual(isApplied, count >= 3)
            try await assertRotates(0, on: b, "\(count) failures")
        }
        XCTAssertEqual(try b.setAside, [bad.name])
        try b.repair(version.itemID)
        try await b.coordinator.refresh()
        try await assertRotate([leave], listing: [version], on: b)
    }
}
