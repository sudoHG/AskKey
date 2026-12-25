import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// A name collision next to this Mac's other work on the item: a restriction built after it opened, an unsent branch
/// resolution, and a hold its held version covers. From the verification of #467. Synthetic values only.
extension SyncResolutionTests {
    /// #467 Astra R1-1: a Hide built while the collision is open, concurrent with the held version, gives way to the
    /// covering version of Rename and Keep Both, which takes in its vector and carries Hidden.
    func testRenameAndKeepBothRetireARestrictionBuiltAfterTheCollisionOpened() async throws {
        for choice in [SyncCollisionChoice.rename("SYNTHETIC-FROZEN-RENAMED"), .keepBoth] {
            let (library, macs) = try await makeMember()
            let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-FROZEN-OWN")
            let item = remote.version.itemID
            try library.create("SYNTHETIC-FROZEN-TAKEN", .ask)
            let held = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-FROZEN-TAKEN", value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, held), [.collision])
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let hide = try XCTUnwrap(try build(library, macs, frozen: true).first, "a restriction, built while frozen")
            XCTAssertEqual(hide.vector.compare(held.version.vector), .concurrent)

            try collisionChoice(library, held, choice)
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [], "\(choice): the restriction gave way")
            let covering = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "\(choice): it publishes")
            XCTAssertEqual(try object(covering.content).components.first?.value, .text("synthetic-b"), "\(choice)")
            XCTAssertEqual(try object(covering.content).permission, .hidden, "\(choice): the outstanding Hide")
            try assertFresh(covering, over: [held.version.vector, hide.vector], macs)
            try confirm(library, [covering])
            XCTAssertFalse(try library.state(id).hasHideIntent, "\(choice): fulfilled")
            XCTAssertEqual(try library.row(id), .hidden, "\(choice)")
        }
    }

    /// #467 Astra R2-1: a branch, arrived or held, is decided after the collision of its original. Decided the other
    /// way round, the collision's covering version would replace the resolution and drop what it resolves.
    func testABranchWaitsForTheCollisionOfItsOriginal() async throws {
        for isHeld in [false, true] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("branch and collision \(isHeld)"), name = "SYNTHETIC-BRANCH-AND-COLLISION"
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(name))),
                           [.applied])
            try library.create("SYNTHETIC-COLLIDING", .ask)
            if isHeld { try await macs.remove("B", by: "A") }
            let branch = try macs.item("B", Macs.id("the branch \(isHeld)"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                       content: Macs.credential(name, value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, branch), [isHeld ? .held : .conflict])
            let renamed = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-COLLIDING", value: "synthetic-a"))
            XCTAssertEqual(try receive(library, macs, renamed), [.collision])
            if isHeld {
                let hold = try XCTUnwrap(try library.vault.syncHolds().first)
                XCTAssertEqual(hold.waitsFor, .collision)
                try keep(library, hold)
                XCTAssertEqual(try library.vault.syncHolds(), [hold])
            } else {
                let shown = try conflict(library)
                XCTAssertEqual(shown.waitsFor, .collision)
                XCTAssertThrowsError(try resolve(library, shown, .keepTheOthers)) {
                    XCTAssertEqual($0 as? SyncResolutionError, .notReady)
                }
            }

            try collisionChoice(library, renamed, .rename("SYNTHETIC-NO-LONGER-COLLIDING"))
            let covering = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
            if isHeld {
                try keep(library, try XCTUnwrap(try library.vault.syncHolds().first))
            } else {
                try resolve(library, try conflict(library), .keepTheOthers)
            }
            let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "held: \(isHeld)")
            XCTAssertEqual(resolution.resolves, [covering.digest, branch.version.digest].sorted(), "held: \(isHeld)")
            XCTAssertEqual(try object(resolution.content).components.first?.value, .text("synthetic-b"))
        }
    }

    /// #467 Astra R2-3: B's held version of an item this Mac has no credential of, then A's version that dominates it
    /// and collides. Rename and Keep Both accept A's, so the hold closes as covered instead of following the new
    /// binding and keeping its version from publishing.
    func testACollisionChoiceClosesTheHoldItsHeldVersionCovers() async throws {
        for choice in [SyncCollisionChoice.rename("SYNTHETIC-COVERING-RENAMED"), .keepBoth] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("covered by a collision")
            try library.create("SYNTHETIC-COVERING-TAKEN", .ask)
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
                "SYNTHETIC-COVERING", value: "synthetic-b"))), [.held])
            let covering = try macs.item("A", item, ["A": 2, "B": 1], content: Macs.credential(
                "SYNTHETIC-COVERING-TAKEN", value: "synthetic-a"))
            XCTAssertEqual(try receive(library, macs, covering), [.collision])
            XCTAssertEqual(try library.vault.syncHolds().count, 1, "a collision accepts nothing yet")

            try collisionChoice(library, covering, choice)
            XCTAssertEqual(try library.vault.syncHolds(), [], "\(choice): covered")
            XCTAssertEqual(try library.state(try credentialID(library, item)).holds, [], "\(choice)")
            let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "\(choice): it publishes")
            XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-a"), "\(choice)")
            try assertFresh(published, over: [covering.version.vector], macs)
        }
    }

    /// #477 Neon R1-2, Fable R2-2: B's collisions, on a credential of this Mac's and on an item new to it, are holds as
    /// soon as B's departure is processed, frozen or not, so no choice for a collision applies them. A's stays a
    /// collision, though its name is free by then: only the retry decides it, and a freeze keeps it.
    func testADepartureTurnsItsMacsCollisionsIntoHolds() async throws {
        for frozen in [false, true] {
            let (library, macs) = try await makeMember()
            let label = "frozen: \(frozen)", taken = "SYNTHETIC-DEPARTED-TAKEN"
            let item = Macs.id("departed collision"), staying = Macs.id("staying collision")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                "SYNTHETIC-DEPARTED-OWN"))), [.applied])
            let id = try credentialID(library, item), holder = try library.create(taken, .ask)
            let ending: [SyncInboundItem] = [
                try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(taken, value: "synthetic-b")),
                try macs.item("B", Macs.id("departed new item"), ["B": 2], content: Macs.credential(taken)),
            ]
            let eligible = try macs.item("A", staying, ["A": 2], content: Macs.credential(taken, value: "synthetic-a"))
            XCTAssertEqual(try receive(library, macs, ending[0], ending[1], eligible), [.collision, .collision, .collision])
            _ = try library.vault.updateTextCredential(id: holder, .init(name: "SYNTHETIC-DEPARTED-FREED",
                                                                         value: "synthetic-value"), using: .allow)

            try await macs.remove("B", by: "A")
            let withdraw: () throws -> [SyncDigest] = {
                try library.vault.withdrawSyncVersions(context: macs.context(
                    frozen: frozen, excluded: try library.vault.syncHeldDigests(), here: "Here"))
            }
            XCTAssertEqual(try withdraw(), [], "\(label): neither was accepted here")
            XCTAssertEqual(try Set(library.vault.syncHolds().map(\.digest)), Set(ending.map(\.version.digest)), label)
            XCTAssertEqual(try library.vault.syncCollisions().map(\.digest), [eligible.version.digest], label)
            XCTAssertEqual(try library.state(id).holds, [ending[0].version.digest.rawValue], label)
            XCTAssertFalse(try library.state(id).contains(.collision), label)
            for held in ending {
                for choice in [SyncCollisionChoice.rename("SYNTHETIC-DEPARTED-RENAMED"), .keepBoth, .discard] {
                    XCTAssertThrowsError(try collisionChoice(library, held, choice), label) {
                        XCTAssertEqual($0 as? SyncResolutionError, .notOpen)
                    }
                }
            }

            let before = try syncRows(library)
            XCTAssertEqual(try withdraw(), [], label)
            XCTAssertEqual(try syncRows(library), before, "\(label): replayed, nothing is written")
            let retried = try library.vault.retrySyncCollisions(context: macs.context(
                frozen: frozen, excluded: try library.vault.syncHeldDigests(), here: "Here"))
            XCTAssertEqual(retried, [frozen ? .collision : .applied], label)
        }
    }

    /// The sealed rows of the items and the holds: each save seals them again.
    private func syncRows(_ library: SyncPermissionLibrary) throws -> [Data] {
        try library.store.db.read { db in
            let records: [Data] = try Data.fetchAll(db, sql: #"SELECT "sealed" FROM "sync_records" ORDER BY "item_id""#)
            let holds: [Data] = try Data.fetchAll(db, sql: #"SELECT "sealed" FROM "sync_held" ORDER BY "item_id", "digest""#)
            return records + holds
        }
    }

    private func collisionChoice(_ library: SyncPermissionLibrary, _ held: SyncInboundItem,
                                 _ choice: SyncCollisionChoice) throws {
        try library.vault.resolveSyncCollision(itemID: held.version.itemID, digest: held.version.digest, choice: choice,
                                               renameSuffix: { $0 == 1 ? "(from B)" : "(from B \($0))" }, using: .allow)
    }

    private func keep(_ library: SyncPermissionLibrary, _ hold: SyncHold) throws {
        try library.vault.decideSyncHolds([hold], choice: .keep,
                                          renameSuffix: { _, number in "(from B \(number))" }, using: .allow)
    }
}
