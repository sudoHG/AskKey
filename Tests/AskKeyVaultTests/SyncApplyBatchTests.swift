import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What the receiver and the sender build on (#476): each arrival prepared for its own step, one failing arrival that
/// stops only itself, the outcome of a version of a credential deleted here for good, and the system fields the
/// next save is made against. Synthetic values only.
final class SyncApplyBatchTests: SyncConflictTestCase {
    /// #457 Fable R1-4 = Astra R1-9: an arrival is prepared for its step only once the one before it is written, never
    /// for the whole batch ahead. Each preparation and each step reads the clock, which tells how many items are here
    /// by then. A frozen Mac, where nothing claims a name, prepares each arrival only for its step (#477 Fable R1-10).
    func testEachArrivalIsPreparedForItsOwnStep() async throws {
        for frozen in [false, true] {
            let clock = BatchClock()
            let (library, macs) = try await makeSyncLibrary(now: clock.now)
            let items = try (0..<3).map { index in
                try macs.item("B", Macs.id("step \(index)"), ["B": 1], content: Macs.credential("SYNTHETIC-STEP-\(index)"))
            }
            let context = try macs.context(frozen: frozen), store = try library.store
            var written: [Int?] = []
            clock.onRead = { _ in
                written.append(try? store.db.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM "sync_records""#) })
            }
            let outcomes = try library.vault.applySyncItems(items, context: context)
            clock.onRead = nil
            XCTAssertEqual(outcomes, [SyncApplyOutcome](repeating: frozen ? .restricted : .applied, count: 3))
            // The plan reads the clock once and prepares each arrival for its claim; then each step prepares its own.
            XCTAssertEqual(written, frozen ? [0] + [0, 0, 0, 0, 0, 0] : [0] + [0, 0, 0] + [0, 0, 1, 1, 2, 2])
        }
    }

    /// #455 Fable R1-9 and #466 Fable R1-5: an arrival whose apply throws is reported and the others go on, before
    /// and after it; offered again once its row reads, it applies.
    func testAnArrivalThatThrowsFailsAloneAndAppliesWhenOfferedAgain() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let items = ["first", "broken", "last"].map { Macs.id("isolated \($0)") }
        for (index, item) in items.enumerated() {
            try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-ISOLATED-\(index)")))
        }
        let sealed = try await library.store.db.write { db in
            let sealed = try Data.fetchOne(db, sql: #"SELECT "sealed" FROM "sync_records" WHERE "item_id" = ?"#,
                                           arguments: [items[1].rawValue])
            try db.execute(sql: #"UPDATE "sync_records" SET "sealed" = x'00' WHERE "item_id" = ?"#,
                           arguments: [items[1].rawValue])
            return sealed
        }
        let edits = try items.enumerated().map { index, item in
            try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-ISOLATED-\(index)", value: "synthetic-edit"))
        }
        XCTAssertEqual(try library.vault.applySyncItems(edits, context: macs.context()), [.applied, .failed, .applied])
        try await library.store.db.write { db in
            try db.execute(sql: #"UPDATE "sync_records" SET "sealed" = ? WHERE "item_id" = ?"#,
                           arguments: [sealed, items[1].rawValue])
        }
        let broken = try credentialID(library, items[1])
        XCTAssertEqual(try value(library, broken), "synthetic-value", "nothing of it was written")
        XCTAssertEqual(try apply(library, macs, edits[1]), [.applied])
        XCTAssertEqual(try value(library, broken), "synthetic-edit")
    }

    /// A rename cycle whose transaction throws fails as one and commits no temporary name; an arrival outside it
    /// goes on.
    func testARenameCycleThatThrowsFailsAsOne() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let first = Macs.id("cycle one"), second = Macs.id("cycle two")
        try apply(library, macs, try macs.item("B", first, ["B": 1], content: Macs.credential("SYNTHETIC-ONE")),
                  try macs.item("B", second, ["B": 1], content: Macs.credential("SYNTHETIC-TWO")))
        try breakGroupLookups(library)
        let outcomes = try apply(library, macs,
                                 try macs.item("B", first, ["B": 2], content: Macs.credential("SYNTHETIC-TWO")),
                                 try macs.item("B", second, ["B": 2], content: Macs.credential("SYNTHETIC-ONE", group: "SYNTHETIC-GROUP")),
                                 try macs.item("B", Macs.id("outside"), ["B": 1], content: Macs.credential("SYNTHETIC-OUTSIDE")))
        XCTAssertEqual(outcomes, [.failed, .failed, .applied])
        for (item, name) in [(first, "SYNTHETIC-ONE"), (second, "SYNTHETIC-TWO")] {
            XCTAssertEqual(try stored(library, credentialID(library, item)).nameIndex, try nameIndex(library, name))
        }
    }

    /// A cycle in which one arrival no longer prepares runs none of it as a cycle, so no outcome goes to another
    /// arrival's position (#477 Fable R1-6). The one that does prepare would fail.
    func testACycleWithAnArrivalThatNoLongerPreparesRunsEachAlone() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let first = Macs.id("cycle one")
        try apply(library, macs, try macs.item("B", first, ["B": 1], content: Macs.credential("SYNTHETIC-ONE")))
        let context = try macs.context()
        let rename = try macs.item("B", first, ["B": 2], content: Macs.credential("SYNTHETIC-TWO"))
        let verdict = try XCTUnwrap(library.vault.syncVerdict(rename, eligibility: context.eligibility))
        let arrival = try XCTUnwrap(library.vault.prepareSyncArrival(rename, verdict: verdict, key: library.vault.requireKey()))
        let store = try library.store
        try await store.db.write { db in
            try db.execute(sql: #"UPDATE "sync_records" SET "sealed" = x'00'"#)
        }
        XCTAssertEqual(try library.vault.applySyncRenameCycle([arrival], context: context), [.failed])
        XCTAssertNil(try library.vault.applySyncRenameCycle([nil, arrival], context: context))
        XCTAssertNil(try library.vault.applySyncRenameCycle([arrival, nil], context: context))
    }

    /// The conflicting versions a closed branch offers again run after the batch: one that throws loses no outcome.
    func testAReofferThatThrowsKeepsTheBatchsOutcomes() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-REOFFER")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-REOFFER", value: "synthetic-local"),
                                                   using: .allow)
        let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-REOFFER", value: "synthetic-b", group: "SYNTHETIC-GROUP"))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        let cleanup = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-b").cleanup
        try breakGroupLookups(library)
        let free = try macs.item("B", Macs.id("after the cleanup"), ["B": 1], content: Macs.credential("SYNTHETIC-AFTER"))
        XCTAssertEqual(try receive(library, macs, cleanup, free), [.closedBranch, .applied])
        XCTAssertEqual(try library.vault.syncConflicts().map(\.source), [other.version.digest.rawValue], "still open")
    }

    /// What concerns every arrival still throws: the gate, and a closed library.
    func testWhatConcernsEveryArrivalThrows() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = try macs.item("B", Macs.id("gate"), ["B": 1], content: Macs.credential("SYNTHETIC-GATE"))
        library.vault.agentAccessGate.invalidate()
        XCTAssertThrowsError(try apply(library, macs, item)) { error in
            guard case .databaseError(let message)? = error as? VaultError else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "Agent access pause state is invalid.")
        }
        let (locked, lockedMacs) = try await makeSyncLibrary()
        let context = try lockedMacs.context()
        let arrival = try lockedMacs.item("B", Macs.id("locked"), ["B": 1], content: Macs.credential("SYNTHETIC-LOCKED"))
        locked.vault.lock()
        XCTAssertThrowsError(try locked.vault.applySyncItems([arrival], context: context)) { error in
            guard case .vaultLocked? = error as? VaultError else { return XCTFail("\(error)") }
        }
    }

    /// The key or the sync storage that ends in the middle of a batch concerns every arrival left: it throws, and is no
    /// outcome of the arrival it met, in the plan's claims or in a step. The clock ends it, at the read of the second
    /// arrival's preparation. What was written before stays.
    func testWhatEndsForEveryArrivalInTheMiddleOfABatchThrows() async throws {
        // The plan's read, then the arrivals' preparations for their claims; then a preparation and a step's read each.
        for (read, inPlan) in [(3, true), (6, false)] {
            for endsKey in [true, false] {
                let clock = BatchClock(), label = "plan \(inPlan), key \(endsKey)"
                let (library, macs) = try await makeSyncLibrary(now: clock.now)
                let items = try (0..<2).map { index in
                    try macs.item("B", Macs.id("ending \(index)"), ["B": 1], content: Macs.credential("SYNTHETIC-ENDING-\(index)"))
                }
                let context = try macs.context(), store = try library.store
                clock.onRead = { count in
                    guard count == read else { return }
                    if endsKey { library.vault.lock() } else { store.syncSchema = .beforeSync }
                }
                XCTAssertThrowsError(try library.vault.applySyncItems(items, context: context), label) { error in
                    XCTAssertTrue(Vault.concernsEverySyncItem(error), "\(label): \(error)")
                }
                clock.onRead = nil
                let written = try await store.db.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM "sync_records""#) }
                XCTAssertEqual(written, inPlan ? 0 : 1, label)
            }
        }
    }

    // MARK: System fields

    /// Step 4.4: the applied version's digest under the same wrap epoch refreshes only the system fields, which a
    /// version offered again from this Mac's own rows never does.
    func testTheSameWrapEpochRefreshesOnlyTheSystemFields() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("same wrap")
        let version = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-SAME-WRAP")).version
        XCTAssertEqual(try apply(library, macs, fetched(version, 1)), [.applied])
        XCTAssertEqual(try apply(library, macs, fetched(version, 2)), [.wrapRefreshed])
        XCTAssertEqual(try record(library, item)?.payload.applied?.systemFields, Data([2]))
        XCTAssertEqual(try apply(library, macs, fetched(version, 2)), [.ignored], "nothing new")
        XCTAssertEqual(try apply(library, macs, SyncInboundItem(version: version, wrapEpoch: 1)), [.ignored], "no fields")
        var local = try macs.context()
        local.isLocalReoffer = true
        XCTAssertEqual(try library.vault.applySyncItems([fetched(version, 1)], context: local), [.ignored])
        XCTAssertEqual(try record(library, item)?.payload.applied?.systemFields, Data([2]))
        XCTAssertEqual(try library.vault.syncServerRecord(itemID: item)?.systemFields, Data([2]))
    }

    /// #455 Fable R1-8: whatever Receiving did with its content, a record fetched for an item this Mac has a record
    /// of leaves its system fields for the next save, with the version they belong to, and so does a confirmation.
    func testEveryOutcomeKeepsTheNewestServerRecord() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("fields")
        func version(_ counters: [String: UInt64], _ value: String, _ writer: String = "A") throws -> SyncItemVersion {
            try macs.item(writer, item, counters, content: Macs.credential("SYNTHETIC-FIELDS", value: value)).version
        }
        let first = try version(["A": 2], "synthetic-a")
        XCTAssertEqual(try receive(library, macs, fetched(first, 1)), [.applied])
        try assertServer(library, fetched(first, 1), "applied")
        let old = try version(["A": 1], "synthetic-old")
        XCTAssertEqual(try receive(library, macs, fetched(old, 2)), [.ignored])
        try assertServer(library, fetched(old, 2), "ignored")
        XCTAssertEqual(try record(library, item)?.payload.applied?.systemFields, Data([1]), "the applied version's own stay")
        let successor = try version(["A": 3], "synthetic-c")
        XCTAssertEqual(try receive(library, macs, fetched(successor, 3), frozen: true), [.restricted])
        try assertServer(library, fetched(successor, 3), "restricted")
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-FIELDS", value: "synthetic-here"), using: .allow)
        XCTAssertEqual(try receive(library, macs, fetched(successor, 4)), [.conflict])
        try assertServer(library, fetched(successor, 4), "conflict")
        _ = try library.vault.retrySyncCoveringMoves(context: macs.context(here: "Here"))
        try await macs.remove("B", by: "A")
        let removed = try version(["A": 1, "B": 1], "synthetic-b", "B")
        XCTAssertEqual(try receive(library, macs, fetched(removed, 5)), [.held])
        try assertServer(library, fetched(removed, 5), "held")
        let own = try remoteCredential(library, macs, name: "SYNTHETIC-SENT")
        let arrived = try XCTUnwrap(try record(library, own.item)?.payload.applied?.version())
        XCTAssertEqual(try receive(library, macs, fetched(arrived, 6)), [.wrapRefreshed])
        _ = try library.vault.updateTextCredential(id: own.id, .init(name: "SYNTHETIC-SENT", value: "synthetic-sent"), using: .allow)
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == own.item })
        XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: own.item, digest: built.digest, wrapEpoch: 1,
                                                           systemFields: Data([7]), permit: try macs.permit))
        try assertServer(library, fetched(built, 7), "confirmed")
        XCTAssertNil(try library.vault.syncServerRecord(itemID: Macs.id("unknown")))
    }

    /// The outcomes of a version that never becomes the item's own, each for an item with a record here. A frozen Mac's
    /// open collision too, which returns before it is classified (#477 Fable R1-3, R1-7).
    func testEveryOtherOutcomeKeepsTheNewestServerRecord() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let name = "SYNTHETIC-OUTCOMES", item = try remoteCredential(library, macs, name: name).item
        let applied = try XCTUnwrap(try record(library, item)?.payload.applied?.version())
        XCTAssertEqual(try receive(library, macs, fetched(applied, 1, wrapEpoch: 2)), [.wrapRefreshed])
        func assertKept(_ arrival: SyncInboundItem, _ outcome: SyncApplyOutcome, frozen: Bool = false) throws {
            XCTAssertEqual(try receive(library, macs, arrival, frozen: frozen), [outcome])
            try assertServer(library, arrival, "\(outcome), frozen \(frozen)")
        }
        try assertKept(fetched(applied, 2), .olderWrap)
        try library.create("SYNTHETIC-OUTCOMES-TAKEN", .ask)
        let taken = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-OUTCOMES-TAKEN")).version
        try assertKept(fetched(taken, 3), .collision)
        try assertKept(fetched(taken, 4), .collision, frozen: true)
        let newer = try macs.item("A", item, ["A": 3], content: Data("future".utf8), contentFormat: 2).version
        try assertKept(fetched(newer, 5), .newer)
        let branch = try macs.item("B", Macs.id("outcomes branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential(name, value: "synthetic-b")).version
        try assertKept(fetched(branch, 6), .conflict)
        let cleanup = try macs.item("A", branch.itemID, ["A": 4, "B": 1], kind: .branch, origin: item,
                                    resolves: [applied.digest, branch.digest], content: nil).version
        try assertKept(fetched(cleanup, 7), .closedBranch)
        let leaving = try macs.item("C", item, ["A": 1, "C": 1], content: Macs.credential(name, value: "synthetic-c")).version
        try await macs.leave("C")
        try assertKept(fetched(leaving, 8), .staged)
    }

    /// A record set aside is no version of the item: one of another kind leaves the stored server record as it is.
    func testARecordSetAsideLeavesTheServerRecord() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("set aside")
        let version = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-SET-ASIDE")).version
        XCTAssertEqual(try receive(library, macs, fetched(version, 1)), [.applied])
        let other = try group(macs, "A", item, ["A": 2], "SYNTHETIC-SET-ASIDE").version
        XCTAssertEqual(try receive(library, macs, fetched(other, 2)), [.setAside])
        try assertServer(library, fetched(version, 1), "setAside")
    }

    /// The deletion that a Mac since removed published was applied here and its copy then deleted for good. Another Mac
    /// discards that deletion, so its covering version brings the credential back (`HeldDiscard.swift`): this member
    /// drops it, with nothing recreated and nothing queued, keeps the server's record, and closes the deletion's hold
    /// as that Mac decided (#459 Fable R1-8a, #477 Fable R1-1). A freeze only keeps it staged, so the thaw offers it
    /// again.
    func testAMemberDropsAVersionOfACredentialItDeletedForGood() async throws {
        let (library, macs, item, deletion) = try await deletedForGood("SYNTHETIC-KEPT-ELSEWHERE")
        let kept = try macs.item("A", item, ["A": 2, "B": 1], content: Macs.credential("SYNTHETIC-KEPT-ELSEWHERE"))
        XCTAssertEqual(try receive(library, macs, fetched(kept.version, 1), frozen: true), [.restricted])
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [deletion.version.digest], "a freeze closes nothing")
        try assertStaysDeleted(library, item, deletion)
        XCTAssertEqual(try receive(library, macs, fetched(kept.version, 1)), [.deletedHere])
        try assertServer(library, fetched(kept.version, 1), "deletedHere")
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try record(library, item)?.payload.permission?.holds, [])
        try assertStaysDeleted(library, item, deletion)
        XCTAssertEqual(try library.vault.withdrawSyncVersions(context: macs.context(here: "Here")), [], "it stays closed")
        XCTAssertEqual(try build(library, macs), [], "nothing to publish")
    }

    /// Only an eligible version closes it: one of a Mac removed too is held beside it, and the version that decides
    /// both closes both.
    func testARemovedMacsVersionClosesNoHoldOfACredentialDeletedForGood() async throws {
        let (library, macs, item, deletion) = try await deletedForGood("SYNTHETIC-KEPT-BY-NONE", adding: ["B", "C", "Here"])
        let removed = try macs.item("C", item, ["A": 1, "B": 1, "C": 1], content: Macs.credential("SYNTHETIC-KEPT-BY-NONE"))
        try await macs.remove("C", by: "A")
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        XCTAssertEqual(try Set(library.vault.syncHolds().map(\.digest)), [deletion.version.digest, removed.version.digest])
        try assertStaysDeleted(library, item, deletion)
        let kept = try macs.item("A", item, ["A": 2, "B": 1, "C": 1], content: Macs.credential("SYNTHETIC-KEPT-BY-NONE"))
        XCTAssertEqual(try receive(library, macs, kept), [.deletedHere])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        try assertStaysDeleted(library, item, deletion)
    }

    /// #477 Neon R1-4: this Mac deleted a credential for good, and A's concurrent edit of it arrived as a conflict, on the
    /// original or on a branch. B keeps the edit and publishes over both sides. That version recreates nothing here, but
    /// it closes the conflict as it does everywhere; a choice here would reopen what B decided.
    func testAVersionOfACredentialDeletedForGoodClosesTheConflictItDecides() async throws {
        enum Side { case original, branch, originalAgainstOwnBranch }
        for side in [Side.original, .branch, .originalAgainstOwnBranch] {
            let (library, macs) = try await makeMember(), label = "\(side)", name = "SYNTHETIC-DECIDED-ELSEWHERE"
            let (item, id) = try remoteCredential(library, macs, name: name)
            try library.vault.deleteTextCredential(id: id, using: .allow)
            try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
            var mine = try XCTUnwrap(try build(library, macs).first, label)
            if side != .originalAgainstOwnBranch { try confirm(library, [mine]) }
            let edit = try Macs.credential(name, value: "synthetic-edit")
            let other = side == .branch
                ? try macs.item("A", Macs.id("edited branch"), ["A": 2], kind: .branch, origin: item, content: edit)
                : try macs.item("A", item, ["A": 2], content: edit)
            XCTAssertEqual(try receive(library, macs, other), [.conflict], label)
            if side == .originalAgainstOwnBranch {
                mine = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch }, label)
            }
            let before = try XCTUnwrap(try record(library, item)?.payload, label)
            XCTAssertEqual(before.permission?.reasons.map(\.kind), [.conflict], label)

            let kept = try macs.item("B", item, ["A": 2, "B": 1, "Here": mine.vector.counter(for: try here(macs))],
                                     resolves: [mine.digest, other.version.digest], content: edit)
            XCTAssertEqual(try receive(library, macs, kept, frozen: true), [.restricted], label)
            XCTAssertEqual(try library.vault.syncConflicts().map(\.kind), [.deletedHere], "\(label): a freeze closes nothing")
            XCTAssertEqual(try receive(library, macs, kept), [.deletedHere], label)
            XCTAssertEqual(try library.vault.syncConflicts(), [], label)
            let after = try XCTUnwrap(try record(library, item)?.payload, label)
            XCTAssertNil(after.conflicts, label)
            XCTAssertNil(after.ownBranch, label)
            XCTAssertEqual(after.permission?.reasons, [], label)
            XCTAssertEqual(after.applied, before.applied, "\(label): what this Mac applied last stays")
            XCTAssertEqual(after.deleted, true, label)
            if side != .original {
                let branch = side == .branch ? other.version.itemID : mine.itemID
                XCTAssertEqual(try record(library, branch)?.payload.closed, true, label)
            }
            let rows = try library.vault.listTextCredentials() + library.vault.listRecycledTextCredentials()
            XCTAssertEqual(rows.map(\.id), [], "\(label): nothing is recreated")
            XCTAssertEqual(try build(library, macs), [], "\(label): nothing to publish")
        }
    }

    // MARK: Helpers

    /// A member that applied B's deletion of A's credential and deleted its copy for good, then learned that B was
    /// removed: the deletion is held, undecided.
    private func deletedForGood(_ name: String, adding others: [String] = ["B", "Here"]) async throws
        -> (library: SyncPermissionLibrary, macs: Macs, item: SyncID, deletion: SyncInboundItem) {
        let (library, macs) = try await makeMember(adding: others)
        let own = try remoteCredential(library, macs, name: name)
        let deletion = try macs.item("B", own.item, ["A": 1, "B": 1], content: nil)
        XCTAssertEqual(try receive(library, macs, deletion), [.applied])
        try library.vault.permanentlyDeleteRecycledTextCredential(id: own.id, using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try library.vault.withdrawSyncVersions(context: macs.context(here: "Here")), [deletion.version.digest])
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [deletion.version.digest])
        try assertStaysDeleted(library, own.item, deletion)
        return (library, macs, own.item, deletion)
    }

    /// No row, no intent and no tombstone owed: the item's version is B's deletion, and its deletion marker is set.
    private func assertStaysDeleted(_ library: SyncPermissionLibrary, _ item: SyncID, _ deletion: SyncInboundItem,
                                    line: UInt = #line) throws {
        let rows = try library.vault.listTextCredentials() + library.vault.listRecycledTextCredentials()
        XCTAssertEqual(rows.map(\.id), [], line: line)
        XCTAssertEqual(try intents(library), [], line: line)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [], line: line)
        let payload = try record(library, item)?.payload
        XCTAssertEqual(try payload?.applied?.version().digest, deletion.version.digest, line: line)
        XCTAssertEqual(payload?.deleted, true, line: line)
    }

    /// The version as a record fetched with these system fields.
    private func fetched(_ version: SyncItemVersion, _ fields: UInt8, wrapEpoch: UInt32 = 1) -> SyncInboundItem {
        SyncInboundItem(version: version, wrapEpoch: wrapEpoch, systemFields: Data([fields]))
    }

    /// The stored server record is `arrival`'s, whole.
    private func assertServer(_ library: SyncPermissionLibrary, _ arrival: SyncInboundItem, _ outcome: String,
                              line: UInt = #line) throws {
        let server = try library.vault.syncServerRecord(itemID: arrival.version.itemID)
        XCTAssertNotNil(server, outcome, line: line)
        XCTAssertEqual(server, SyncServerRecord(arrival), outcome, line: line)
    }

    private func remoteCredential(_ library: SyncPermissionLibrary, _ macs: Macs, name: String) throws
        -> (item: SyncID, id: String) {
        let item = Macs.id(name)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(name))), [.applied])
        return (item, try credentialID(library, item))
    }

    /// An unrelated credential whose row no longer authenticates, which an arrival naming a group reads.
    private func breakGroupLookups(_ library: SyncPermissionLibrary) throws {
        let id = try library.create("SYNTHETIC-TAMPERED", .ask)
        try library.store.db.write { try $0.execute(sql: "UPDATE credentials SET updated_at = 'synthetic' WHERE id = ?", arguments: [id]) }
    }

    private func nameIndex(_ library: SyncPermissionLibrary, _ name: String) throws -> Data {
        CredentialIndex.hash(normalizedName: CredentialName.normalized(name), vaultKey: try library.vault.requireKey())
    }
}

/// A clock that calls `onRead` with the number of its reads since `onRead` was set. A read inside the call is not one.
private final class BatchClock {
    var onRead: ((Int) -> Void)? {
        didSet { reads = 0 }
    }
    private var reads = 0
    private var isReading = false

    func now() -> Date {
        if let onRead, !isReading {
            isReading = true
            defer { isReading = false }
            reads += 1
            onRead(reads)
        }
        return Date()
    }
}
