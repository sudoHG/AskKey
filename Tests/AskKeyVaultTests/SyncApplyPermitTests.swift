import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Every transaction of a pass runs under its operation's permit (credential-sync spec → Transport seam): once that
/// ends, nothing applies, withdraws, is offered again or is built. Synthetic values only.
final class SyncApplyPermitTests: SyncConflictTestCase {
    func testAnEndedPermitWritesNothing() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        // B's version, this Mac's Hide over it, and A's version that covers both: a withdrawal, a covering move and, until
        // then, a conflict to build.
        let item = Macs.id("covered"), conflicted = Macs.id("conflicted")
        try receive(library, macs, try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential("SYNTHETIC-COVERED", value: "b")))
        try vault.updateCredentialPermission(id: try credentialID(library, item), permission: .hidden, using: .allow)
        try receive(library, macs, try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential("SYNTHETIC-COVERED", value: "a")))
        // An unsent edit in conflict, a collision and a format this reader has learned since.
        try receive(library, macs, try macs.item("A", conflicted, ["A": 1], content: Macs.credential("SYNTHETIC-CONFLICTED")))
        _ = try vault.updateTextCredential(id: try credentialID(library, conflicted),
                                           .init(name: "SYNTHETIC-CONFLICTED", value: "synthetic-local"), using: .allow)
        let remote = try macs.item("A", conflicted, ["A": 2], content: Macs.credential("SYNTHETIC-CONFLICTED", value: "a2"))
        XCTAssertEqual(try receive(library, macs, remote), [.conflict])
        try library.create("SYNTHETIC-HOLDER", .ask)
        let collision = try macs.item("A", Macs.id("collided"), ["A": 1], content: Macs.credential("SYNTHETIC-HOLDER"))
        XCTAssertEqual(try receive(library, macs, collision), [.collision])
        // Its content does not validate, so the retry writes once: it sets the record aside.
        let understood = try macs.item("A", Macs.id("newer"), ["A": 1], content: Data("{}".utf8))
        try library.store.writeSyncTables { try $0.hold(understood, reason: .newerFormat) }
        try await macs.remove("B", by: "A")

        /// Each check takes one of the checks left.
        final class Access: @unchecked Sendable {
            var checks = Int.max
            func check() -> Bool {
                checks -= 1
                return checks >= 0
            }
        }
        let access = Access()
        let permit = SyncPermit(try macs.access.permit { access.check() }, libraryID: library.libraryID, userRecordName: "synthetic-account")
        let context = SyncApplyContext(permit: permit, eligibility: SyncEligibility(state: try macs.state), frozen: false,
                                       ownDevice: try here(macs))
        var taken = 0
        let building = SyncBuildContext(permit: permit, libraryID: library.libraryID, writerAdmission: try XCTUnwrap(macs.admissions["Here"]),
                                        epoch: 1, identity: try macs.identity("Here"), frozen: false) { [counters] in
            taken += 1
            return counters.next()
        }
        let arrival = try macs.item("A", Macs.id("arrival"), ["A": 1], content: Macs.credential("SYNTHETIC-ARRIVAL"))
        let steps: [(name: String, run: () throws -> Int)] = [
            ("an arrival", { try vault.applySyncItems([arrival], context: context).count }),
            ("a branch", { try vault.buildSyncConflictSides(building).count }),
            ("a withdrawal", { try vault.withdrawSyncVersions(context: context).count }),
            ("a newer format", { try vault.retrySyncNewerFormats(context: context).count }),
            ("a collision", { try vault.retrySyncCollisions(context: context).count }),
            ("a build", { try vault.buildSyncVersions(building).count })
        ]
        func changes() throws -> Int { try library.store.db.read { try Int.fetchOne($0, sql: "SELECT total_changes()") ?? 0 } }
        access.checks = 0
        let before = try changes()
        for step in steps {
            XCTAssertThrowsError(try step.run(), step.name) { XCTAssertEqual($0 as? SyncTransportError, .stalePermit, step.name) }
            XCTAssertEqual(try changes(), before, step.name)
        }
        // It ends after the conflicts were prepared: nothing is built, and no further item takes a counter.
        (access.checks, taken) = (1, 0)
        XCTAssertThrowsError(try vault.buildSyncVersions(building)) { XCTAssertEqual($0 as? SyncTransportError, .stalePermit) }
        XCTAssertEqual(try vault.syncBuiltVersions(), [])
        XCTAssertEqual(taken, 1)
        // The same steps under a permit that stands each do something, and none waits for an exclusive change left behind.
        access.checks = .max
        for step in steps { XCTAssertGreaterThan(try step.run(), 0, step.name) }
    }
}
