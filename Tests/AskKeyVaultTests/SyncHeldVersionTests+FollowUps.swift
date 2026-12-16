import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c items 5, 6, 12 and 13: Keep the Edit beside an independent held branch, a kept branch republished past a
/// later version of its original, the decision mark through an automatic resolution, and a group's automatic
/// Discard that settles its conflict too. Synthetic values only.
extension SyncHeldVersionTests {
    /// #464 Astra R1-3 = Fable R1-3: a held branch from the removed Mac waits for the delete-versus-edit conflict on
    /// its original, and Keep the Edit no longer waits for that held branch. This Mac's edit moves to a new item; the
    /// held branch stays with the original, where it is decided afterwards as an edit of a deleted credential.
    func testKeepTheEditGoesAheadWhileAnIndependentHeldBranchWaitsOnTheOriginal() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("edit beside a held branch")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-EDIT-HELD"))), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-EDIT-HELD", value: "synthetic-here"),
                                                   using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: nil)), [.conflict])
        try send(library, macs)
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", Macs.id("the held branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                 content: Macs.credential("SYNTHETIC-EDIT-HELD", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        XCTAssertFalse(try onlyHold(library).isReady, "the conflict on the original comes first")
        let shown = try conflict(library)
        XCTAssertEqual(shown.kind, .deletedThere)
        try resolve(library, shown, .keepTheEdit)
        XCTAssertEqual(try value(library, id), "synthetic-here")
        XCTAssertNotEqual(try library.store.readSyncTables { try $0.itemRecord(credentialID: id)?.itemID }, item,
                          "this Mac's edit is a new item")
        var rounds = 0
        while try !send(library, macs).isEmpty, rounds < 5 { rounds += 1 }
        let hold = try onlyHold(library)
        XCTAssertTrue(hold.isReady, "once the resolution is built")
        try decide(library, hold, .keep)
        let values = try library.boundRecords().compactMap { try value(library, $0.credentialID) }
        XCTAssertEqual(Set(values), ["synthetic-here", "synthetic-b"], "the held edit, kept as its own credential")
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
    }

    /// R5 Astra R1-4 = Fable R1-2: a Hide built on the original after its kept branch dominates that branch, so a Mac
    /// that takes the Hide first would ignore it. The branch is queued again and takes a later counter, concurrent
    /// with the Hide, and that Mac shows the conflict.
    func testALaterVersionOfTheOriginalRepublishesTheKeptBranchItDominates() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("kept then hidden")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-KEPT-HIDE"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-KEPT-HIDE", value: "synthetic-here"),
                                                   using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential(
            "SYNTHETIC-KEPT-HIDE", value: "synthetic-b"))), [.held])
        try decide(library, try onlyHold(library), .keep)
        let kept = try send(library, macs)
        let keptVersion = try XCTUnwrap(kept.first { $0.itemID == item })
        let branch = try XCTUnwrap(kept.first { $0.kind == .branch })
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
        XCTAssertEqual(hidden.vector.compare(branch.vector), .dominates, "the Hide takes in this Mac's counter")
        XCTAssertFalse(try conflict(library).isReady, "until the branch's new version is confirmed")
        let republished = try XCTUnwrap(try send(library, macs).first { $0.itemID == branch.itemID }, "queued again")
        XCTAssertEqual(republished.vector.compare(hidden.vector), .concurrent)
        XCTAssertEqual(try object(republished.content).components.first?.value, .text("synthetic-here"))
        XCTAssertTrue(try conflict(library).isReady)

        let other = try secondMac(library)
        XCTAssertEqual(try receive(on: other, macs, first, arrival(keptVersion), arrival(hidden), arrival(branch)),
                       [.applied, .applied, .applied, .ignored], "covered by the Hide")
        XCTAssertEqual(try receive(on: other, macs, arrival(republished)), [.conflict])
        XCTAssertEqual(try other.vault.syncConflicts().count, 1)
    }

    /// R4 Astra R1-5: an automatic resolution that consumes a Keep's intent keeps its decision mark, so a later
    /// decision never takes the kept content for a local edit.
    func testAnAutomaticResolutionOfADecisionsIntentKeepsItsMark() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("automatic over a decision")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-AUTOMATIC-MARK"))), [.applied])
        try await macs.remove("B", by: "A")
        let removed = try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential(
            "SYNTHETIC-AUTOMATIC-MARK", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 5], content: Macs.credential(
            "SYNTHETIC-AUTOMATIC-MARK", value: "synthetic-b"))), [.conflict], "the same content on A")
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item])
        XCTAssertNil(try record(library, item)?.payload.conflicts, "an automatic resolution")
        let stored = try XCTUnwrap(try library.vault.syncBuiltVersions().first)
        XCTAssertEqual(stored.decision?.held, removed.version.digest.rawValue, "the decision's mark")
    }

    /// Astra R1-11: a group's automatic Discard of a held version also takes in an eligible version open as a
    /// conflict on the group, so one version disposes of the hold and settles the conflict. The group stays present
    /// when either side has it: this Mac's eligible version, or the conflict side (#466 Astra R1-7). When neither has
    /// it, it is absent, whatever the discarded version says (#467 Astra R1-4 = Fable R1-5).
    func testAGroupsAutomaticDiscardAlsoSettlesItsConflict() async throws {
        for (own, other, expected) in [(false, true, true), (true, false, true), (false, false, false)] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("group held and conflicted \(own) \(other)")
            XCTAssertEqual(try receive(library, macs, try group(macs, "A", item, ["A": 1], "SYNTHETIC-GROUP", present: own)),
                           [.applied])
            let removed = try group(macs, "B", item, ["A": 1, "B": 1], "SYNTHETIC-GROUP")
            XCTAssertEqual(try receive(library, macs, removed), [.applied])
            let side = try group(macs, "A", item, ["A": 2], "SYNTHETIC-GROUP", present: other)
            XCTAssertEqual(try receive(library, macs, side), [.conflict])
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try withdraw(library, macs), [removed.version.digest])
            let built = try build(library, macs)
            XCTAssertEqual(built.map(\.itemID), [item])
            let discard = try XCTUnwrap(built.first)
            XCTAssertEqual(discard.vector.compare(removed.version.vector), .dominates)
            XCTAssertEqual(discard.vector.compare(side.version.vector), .dominates, "the conflict's automatic resolution")
            XCTAssertEqual(try groupObject(discard.content).present, expected,
                           "present on this Mac: \(own), on the side: \(other)")
            XCTAssertNil(try record(library, item)?.payload.conflicts)
            try confirm(library, built)
            XCTAssertEqual(try build(library, macs), [], "nothing more for the group")
        }
    }
}
