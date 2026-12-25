import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// A row that does not open hides only itself: the rest of each list that the person decides on is there, with how many are
/// missing, and a change from another Mac still applies.
extension SyncUnreadableRowTests {
    /// A's original of `name` and B's branch of it.
    private func branched(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String) throws -> (item: SyncID, branch: SyncItemVersion) {
        let item = Macs.id(name)
        let branch = try macs.item("B", Macs.id("branch of \(name)"), ["B": 1], kind: .branch, origin: item, content: Macs.credential(
            name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(name)), branch), [.applied, .conflict])
        return (item, branch.version)
    }

    /// The row of a credential in conflict, of a branch, and of what this Mac built for a branch of its own. Each is one
    /// conflict that the list cannot show.
    func testADamagedRowHidesOnlyItsOwnConflict() async throws {
        for damaged in ["original", "branch", "built"] {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault
            let (item, _) = try branched(library, macs, "SYNTHETIC-WHOLE")
            if damaged == "built" {
                // A Keep turned this Mac's edit into a branch, which is built and not confirmed.
                let (other, _) = try branched(library, macs, "SYNTHETIC-RESOLVED"), kept = Macs.id("kept")
                XCTAssertEqual(try receive(library, macs, try macs.item("A", kept, ["A": 1], content: Macs.credential("SYNTHETIC-DAMAGED"))), [.applied])
                _ = try vault.updateTextCredential(id: credentialID(library, kept), .init(name: "SYNTHETIC-DAMAGED", value: "synthetic-own"), using: .allow)
                try await macs.remove("C", by: "A")
                let held = try macs.item("C", kept, ["A": 1, "C": 1], content: Macs.credential("SYNTHETIC-DAMAGED", value: "synthetic-c"))
                XCTAssertEqual(try receive(library, macs, held), [.held])
                let hold = try XCTUnwrap(vault.syncHolds().first { $0.digest == held.version.digest })
                try vault.decideSyncHolds([hold], choice: .keep, renameSuffix: { _, number in "\(number)" }, using: .allow)
                let built = try XCTUnwrap(build(library, macs).first { $0.kind == .branch })
                XCTAssertEqual(Set(try vault.syncConflicts().map(\.itemID)), [item, other, kept])
                try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(built.itemID).text)
                let conflicts = try vault.syncConflicts()
                XCTAssertEqual(Set(conflicts.map(\.itemID)), [item, other])
                XCTAssertEqual(conflicts.missingCount, 1)
                XCTAssertGreaterThan(try vault.syncOutboundStatus(writer: here(macs)).unreadableCount, 0, "the status says so too")
                // A change that names a branch looks at every branch.
                let branch = try branch(library, of: other)
                XCTAssertEqual(try receive(library, macs, try macs.item("A", other, ["A": 2, "B": 1], resolves: [branch.0, branch.1],
                                                                        content: Macs.credential("SYNTHETIC-RESOLVED", value: "synthetic-next"))), [.applied])
                XCTAssertEqual(try vault.syncConflicts().map(\.itemID), [item])
                continue
            }
            let (other, branch) = try branched(library, macs, "SYNTHETIC-DAMAGED")
            XCTAssertEqual(try vault.syncConflicts().count, 2)
            try breakRow(library, "sync_records", "item_id", (damaged == "original" ? other : branch.itemID).rawValue)
            let conflicts = try vault.syncConflicts()
            XCTAssertEqual(conflicts.map(\.itemID), [item], damaged)
            XCTAssertEqual(conflicts.missingCount, 1, damaged)
            XCTAssertEqual(try vault.syncStoredStatus().unreadableItems.count, 1, "\(damaged): the status says so too")
        }
    }

    /// The digests of the original's version and of its branch, which a resolution names.
    private func branch(_ library: SyncPermissionLibrary, of item: SyncID) throws -> (SyncDigest, SyncDigest) {
        try library.store.readSyncTables { tables in
            let original = try XCTUnwrap(tables.itemRecord(item)?.payload.applied?.version().digest)
            return (original, try XCTUnwrap(tables.branchRecords(origin: item).first?.payload.applied?.version().digest))
        }
    }

    func testADamagedRowHidesOnlyItsOwnCollisionAndHold() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault
        var arrivals: [SyncInboundItem] = []
        for (index, name) in ["SYNTHETIC-ONE", "SYNTHETIC-TWO"].enumerated() {
            try library.create(name, .ask)
            arrivals.append(try macs.item("B", Macs.id("collision \(name)"), ["B": UInt64(index + 1)], content: Macs.credential(name)))
            XCTAssertEqual(try receive(library, macs, arrivals[index]), [.collision])
        }
        try await macs.remove("C", by: "A")
        var held: [SyncInboundItem] = []
        for (index, name) in ["SYNTHETIC-THREE", "SYNTHETIC-FOUR"].enumerated() {
            held.append(try macs.item("C", Macs.id(name), ["C": UInt64(index + 1)], content: Macs.credential(name)))
            XCTAssertEqual(try receive(library, macs, held[index]), [.held])
        }
        for item in [arrivals[0], held[0]] { try breakRow(library, "sync_held", "digest", item.version.digest.rawValue) }
        let collisions = try vault.syncCollisions(), holds = try vault.syncHolds()
        XCTAssertEqual(collisions.map(\.digest), [arrivals[1].version.digest])
        XCTAssertEqual(holds.map(\.digest), [held[1].version.digest])
        XCTAssertEqual([collisions.missingCount, holds.missingCount], [1, 1])
        XCTAssertEqual(try vault.syncStoredStatus().unreadableHolds.count, 2, "the status says so too")
    }

    /// Without the names, the lists name no Mac.
    func testADamagedMemberListOnlyTakesTheNamesAway() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        let member = SyncMemberList.Entry(library: macs.libraryID, admission: try XCTUnwrap(macs.admissions["B"]), device: try macs.identity("B").deviceID,
                                          name: "B", admittedAt: Date(timeIntervalSince1970: 1_800_000_000), position: 1, signer: nil,
                                          departure: nil, isOnPath: true)
        try library.store.writeSyncTables { try $0.saveMembers([member], of: macs.libraryID) }
        _ = try branched(library, macs, "SYNTHETIC-NAMED")
        XCTAssertEqual(try vault.syncConflicts().map(\.macName), ["B"])
        try breakRow(library, "sync_state", "key", "members")
        let conflicts = try vault.syncConflicts()
        XCTAssertEqual(conflicts.map(\.macName), [nil])
        XCTAssertEqual(conflicts.missingCount, 0)
        XCTAssertEqual(try vault.syncHolds(), [])
        XCTAssertEqual(try vault.syncCollisions(), [])
        try library.store.writeSyncTables { try $0.saveMembers([member], of: macs.libraryID) }
        XCTAssertEqual(try vault.syncConflicts().map(\.macName), ["B"], "written anew")
    }

    /// An event that does not open is skipped, and the next change from another Mac, which adds one, deletes it.
    func testADamagedEventStopsNoChange() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        let (item, branch) = try branched(library, macs, "SYNTHETIC-EVENTS")
        _ = try remoteCredential(library, macs, "SYNTHETIC-KNOWN", counter: 4)
        let before = try events(library)
        XCTAssertGreaterThan(before.count, 1)
        func sequences() throws -> [Int64] {
            try library.store.db.read { try Int64.fetchAll($0, sql: #"SELECT "sequence" FROM "sync_events" ORDER BY "sequence""#) }
        }
        let last = try XCTUnwrap(sequences().last)
        try breakRow(library, "sync_events", "sequence", last)
        XCTAssertEqual(try events(library), Array(before.dropFirst()), "newest first")
        let original = try XCTUnwrap(record(library, item)?.payload.applied?.version().digest)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2, "B": 1], resolves: [original, branch.digest],
                                                                content: Macs.credential("SYNTHETIC-EVENTS", value: "synthetic-next"))), [.applied])
        XCTAssertEqual(try vault.syncConflicts(), [])
        XCTAssertEqual(Array(try events(library).dropFirst()), Array(before.dropFirst()))
        XCTAssertEqual(try sequences().count, try events(library).count, "every row opens again")
    }

    /// The person can also ignore a marker that does not open. It becomes one without system fields, which the next send
    /// takes as a record that it has to read first.
    func testADamagedMarkerIsIgnored() async throws {
        let (library, _) = try await makeMember(), vault = library.vault
        try vault.setSyncRecordsAside(["i_first", "i_second"].map { .init(recordName: $0, systemFields: Data($0.utf8)) })
        try breakRow(library, "sync_set_aside", "record_name", "i_first")
        XCTAssertEqual(try vault.syncSetAsideRecords().map(\.recordName), ["i_second"])
        XCTAssertEqual(Set(try vault.ignoreSyncSetAsideRecords(using: .allow)), ["i_first", "i_second"])
        let records = Dictionary(uniqueKeysWithValues: try vault.syncSetAsideRecords().map { ($0.recordName, $0) })
        XCTAssertEqual(records.values.map(\.ignored), [true, true])
        XCTAssertNil(records["i_first"]?.systemFields)
        XCTAssertEqual(records["i_second"]?.systemFields, Data("i_second".utf8))
        XCTAssertEqual(try vault.ignoreSyncSetAsideRecords(using: .allow), [], "nothing is left to ignore")
    }
}
