import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What the receiver and the sender build on (#476): one arrival's content in memory at a time, one failing arrival
/// that stops only itself, the outcome of a version of a credential deleted here for good, and the system fields the
/// next save is made against. Synthetic values only.
final class SyncApplyBatchTests: SyncConflictTestCase {
    /// #457 Fable R1-4 = Astra R1-9: a batch keeps no decoded content or encrypted row past its arrival's step.
    func testABatchHoldsOneArrivalsContentAtATime() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let size = 2 << 20, count = 24
        let items = try (0..<count).map { index in
            try macs.item("B", Macs.id("large \(index)"), ["B": 1], content: Macs.credential(
                "SYNTHETIC-LARGE-\(index)", value: String(repeating: "x", count: size)))
        }
        let context = try macs.context()
        let sampler = FootprintSampler()
        let outcomes = try library.vault.applySyncItems(items, context: context)
        let growth = sampler.stop()
        XCTAssertEqual(outcomes, [SyncApplyOutcome](repeating: .applied, count: count))
        XCTAssertLessThan(growth, UInt64(size * count), "decoded content and encrypted rows of the whole batch take twice this")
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
        XCTAssertThrowsError(try apply(library, macs, item))
        let (locked, lockedMacs) = try await makeSyncLibrary()
        let context = try lockedMacs.context()
        let arrival = try lockedMacs.item("B", Macs.id("locked"), ["B": 1], content: Macs.credential("SYNTHETIC-LOCKED"))
        locked.vault.lock()
        XCTAssertThrowsError(try locked.vault.applySyncItems([arrival], context: context))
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
        func assertServer(_ version: SyncItemVersion, _ fields: UInt8, _ outcome: String) throws {
            let server = try library.vault.syncServerRecord(itemID: version.itemID)
            XCTAssertEqual(server?.systemFields, Data([fields]), outcome)
            XCTAssertEqual(server?.version, SyncVersionReference(version), outcome)
            XCTAssertEqual(server?.wrapEpoch, 1, outcome)
        }
        let first = try version(["A": 2], "synthetic-a")
        XCTAssertEqual(try receive(library, macs, fetched(first, 1)), [.applied])
        try assertServer(first, 1, "applied")
        let old = try version(["A": 1], "synthetic-old")
        XCTAssertEqual(try receive(library, macs, fetched(old, 2)), [.ignored])
        try assertServer(old, 2, "ignored")
        XCTAssertEqual(try record(library, item)?.payload.applied?.systemFields, Data([1]), "the applied version's own stay")
        let successor = try version(["A": 3], "synthetic-c")
        XCTAssertEqual(try receive(library, macs, fetched(successor, 3), frozen: true), [.restricted])
        try assertServer(successor, 3, "restricted")
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-FIELDS", value: "synthetic-here"), using: .allow)
        XCTAssertEqual(try receive(library, macs, fetched(successor, 4)), [.conflict])
        try assertServer(successor, 4, "conflict")
        _ = try library.vault.retrySyncCoveringMoves(context: macs.context(here: "Here"))
        try await macs.remove("B", by: "A")
        let removed = try version(["A": 1, "B": 1], "synthetic-b", "B")
        XCTAssertEqual(try receive(library, macs, fetched(removed, 5)), [.held])
        try assertServer(removed, 5, "held")
        let own = try remoteCredential(library, macs, name: "SYNTHETIC-SENT")
        let arrived = try XCTUnwrap(try record(library, own.item)?.payload.applied?.version())
        XCTAssertEqual(try receive(library, macs, fetched(arrived, 6)), [.wrapRefreshed])
        _ = try library.vault.updateTextCredential(id: own.id, .init(name: "SYNTHETIC-SENT", value: "synthetic-sent"), using: .allow)
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == own.item })
        XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: own.item, digest: built.digest, wrapEpoch: 1,
                                                           systemFields: Data([7])))
        try assertServer(built, 7, "confirmed")
        XCTAssertNil(try library.vault.syncServerRecord(itemID: Macs.id("unknown")))
    }

    // MARK: Helpers

    /// The version as a record fetched with these system fields.
    private func fetched(_ version: SyncItemVersion, _ fields: UInt8) -> SyncInboundItem {
        SyncInboundItem(version: version, wrapEpoch: 1, systemFields: Data([fields]))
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

/// The growth of this process's memory footprint while it runs, sampled on its own thread.
private final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private let start = FootprintSampler.footprint()
    private var peak: UInt64 = 0
    private var stopped = false

    init() {
        peak = start
        Thread.detachNewThread { [self] in
            while sample() { usleep(500) }
            done.signal()
        }
    }

    func stop() -> UInt64 {
        lock.lock()
        stopped = true
        lock.unlock()
        done.wait()
        return peak - start
    }

    private func sample() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        peak = max(peak, Self.footprint())
        return !stopped
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
