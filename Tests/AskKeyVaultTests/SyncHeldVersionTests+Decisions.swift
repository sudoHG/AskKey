import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the cross-review of #464: the rows a decision writes, Keep the Edit, a waiting Hide,
/// overlapping decisions, and a departure's applied branches and groups.
extension SyncHeldVersionTests {
    /// A R1-8, F R1-4: a row Keep creates while frozen takes the freeze, and an open decision's recycle stays in the
    /// row Keep writes.
    func testKeepWritesItsRowAsT8aDoes() async throws {
        let (library, macs) = try await makeMember()
        let fresh = Macs.id("fresh"), recycled = Macs.id("recycled origin"), branchID = Macs.id("recycling branch")
        try library.create("SYNTHETIC-LOCAL", .ask)
        let origin = try macs.item("A", recycled, ["A": 3], content: Macs.credential("SYNTHETIC-RECYCLED"))
        let branch = try macs.item("A", branchID, ["A": 9], kind: .branch, origin: recycled, content: Macs.credential(
            "SYNTHETIC-RECYCLED", value: "synthetic-branch", deletedAt: Date(timeIntervalSince1970: 1_800_000_500)))
        XCTAssertEqual(try receive(library, macs, origin, branch), [.applied, .conflict])
        let originID = try credentialID(library, recycled)
        XCTAssertNotNil(try stored(library, originID).deletedAt)
        try await macs.remove("B", by: "A")
        let arriving = try macs.item("B", fresh, ["B": 2], content: Macs.credential("SYNTHETIC-FRESH", permission: .allowed))
        let over = try macs.item("B", recycled, ["A": 3, "B": 4], content: Macs.credential("SYNTHETIC-RECYCLED",
                                                                                           value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, arriving, over), [.held, .held])
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)

        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == fresh }), .keep)
        let freshID = try credentialID(library, fresh)
        XCTAssertTrue(try library.state(freshID).contains(.freeze))
        XCTAssertEqual(try library.row(freshID), .ask, "frozen, a kept Allow is capped")
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == recycled }), .keep)
        XCTAssertEqual(try library.state(originID).holds, [])
        XCTAssertNotNil(try stored(library, originID).deletedAt, "the open branch's recycle stays")
    }

    /// F R1-7: a waiting change of the permission or recycle state stays here as well as being published, on
    /// Keep and on Discard to the fallback.
    func testAWaitingPermissionOrRecycleChangeStaysHere() async throws {
        let (library, macs) = try await makeMember()
        let toggled = Macs.id("toggled"), binned = Macs.id("binned"), restored = Macs.id("restored")
        let toggledFirst = try macs.item("A", toggled, ["A": 3], content: Macs.credential("SYNTHETIC-TOGGLED", permission: .allowed))
        let binnedFirst = try macs.item("A", binned, ["A": 3], content: Macs.credential("SYNTHETIC-BINNED"))
        let restoredFirst = try macs.item("A", restored, ["A": 3], content: Macs.credential("SYNTHETIC-RESTORED",
                                                                                            permission: .allowed))
        let withdrawn = try macs.item("B", restored, ["A": 3, "B": 2], content: Macs.credential(
            "SYNTHETIC-RESTORED", value: "synthetic-w", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, toggledFirst, binnedFirst, restoredFirst, withdrawn),
                       [.applied, .applied, .applied, .applied])
        let toggledID = try credentialID(library, toggled), binnedID = try credentialID(library, binned)
        let restoredID = try credentialID(library, restored)
        try library.vault.updateCredentialPermission(id: toggledID, permission: .ask, using: .allow)
        try library.vault.updateCredentialPermission(id: restoredID, permission: .ask, using: .allow)
        try library.vault.deleteTextCredential(id: binnedID, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("B", toggled, ["A": 3, "B": 4], content: Macs.credential(
                                       "SYNTHETIC-TOGGLED", value: "synthetic-b", permission: .allowed)),
                                   try macs.item("B", binned, ["A": 3, "B": 5], content: Macs.credential(
                                       "SYNTHETIC-BINNED", value: "synthetic-b"))), [.held, .held])
        for item in [toggled, binned] {
            try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == item }), .keep)
        }
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == restored }), .discard)
        XCTAssertEqual(try library.row(toggledID), .ask, "the waiting Ask every time stays here")
        XCTAssertNotNil(try stored(library, binnedID).deletedAt, "the waiting recycle stays here")
        XCTAssertEqual(try library.row(restoredID), .ask)
        XCTAssertEqual(try value(library, restoredID), "synthetic-value", "back to the fallback's content")
        let built = try build(library, macs)
        XCTAssertEqual(try object(built.first { $0.itemID == toggled }?.content).permission, .ask)
        XCTAssertNotNil(try object(built.first { $0.itemID == binned }?.content).deletedAt)
        XCTAssertEqual(try object(built.first { $0.itemID == restored }?.content).permission, .ask)
    }

    /// A R1-7, F R1-4: a held edit of a credential deleted here is kept as a new credential under a free name.
    func testKeepingAHeldEditOfACredentialDeletedHereTakesAFreeName() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("deleted here"), branchID = Macs.id("edit of deleted")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-EDITED")),
                                   try macs.item("A", item, ["A": 4], content: nil)), [.applied, .applied])
        try await macs.remove("B", by: "A")
        let edit = try macs.item("B", branchID, ["B": 2], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-EDITED", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, edit), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertTrue(try library.vault.listTextCredentials().contains { $0.name == "SYNTHETIC-EDITED (from B)" })
    }

    /// F R1-2: a Hide made during a hold builds a restriction-only version that waits; Keep folds it into the kept
    /// version instead of turning it into a branch.
    func testHideThenKeepFoldsTheHideIntoTheKeptVersion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("hidden waiting")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-HIDING", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential("SYNTHETIC-HIDING", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(restriction.content).permission, .hidden)
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.choices, [.keep, .discard])
        try decide(library, hold, .keep)
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1, "no branch of the old content")
        XCTAssertEqual(try object(built[0].content).components.first?.value, .text("synthetic-b"))
        XCTAssertEqual(try object(built[0].content).permission, .hidden)
        try assertFresh(built[0], over: [held.version.vector, first.version.vector, restriction.vector], macs)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
    }

    /// A R2-3, F N-1: a hold decided before a branch arrives keeps its covering counters in the resolution.
    func testAHoldDecidedBeforeABranchArrivesKeepsItsCoveringCounters() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("decided first"), branchID = Macs.id("branch after")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-FIRST", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 2, "B": 5], content: Macs.credential("SYNTHETIC-FIRST", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .discard)
        let branch = try macs.item("A", branchID, ["A": 6], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-FIRST", value: "synthetic-branch"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try resolve(library, try conflict(library), .keepThisMacs)
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(resolution.content).components.first?.value, .text("synthetic-a"))
        try assertFresh(resolution, over: [held.version.vector, first.version.vector, branch.version.vector], macs)
    }

    /// A R2-2: a hold decided while an independent branch is open builds its covering version at once, and the
    /// branch stays ready to resolve.
    func testAHoldDecidedWhileABranchIsOpenBuildsAndLeavesTheBranchReady() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("branch first"), branchID = Macs.id("open branch")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-OPEN", value: "synthetic-a"))
        let branch = try macs.item("A", branchID, ["A": 6], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-OPEN", value: "synthetic-branch"))
        XCTAssertEqual(try receive(library, macs, first, branch), [.applied, .conflict])
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 2, "B": 5], content: Macs.credential("SYNTHETIC-OPEN", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .keep)
        let built = try build(library, macs)
        let kept = try XCTUnwrap(built.first { $0.itemID == item })
        try assertFresh(kept, over: [held.version.vector, first.version.vector], macs)
        XCTAssertTrue(try conflict(library).isReady)
    }

    /// A R2-2: a held original and a held branch of it arrive before any eligible original. The kept original
    /// builds although the branch's hold is open, and the branch is then ready.
    func testAKeptOriginalBuildsBeforeItsHeldBranchIsDecided() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("held original"), branchID = Macs.id("held branch of it")
        try await macs.remove("B", by: "A")
        let original = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-HELD-ORIGINAL", value: "synthetic-b"))
        let branch = try macs.item("B", branchID, ["B": 3], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-HELD-ORIGINAL", value: "synthetic-branch"))
        XCTAssertEqual(try receive(library, macs, original, branch), [.held, .held])
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == item }), .keep)
        let kept = try build(library, macs)
        XCTAssertEqual(kept.map(\.itemID), [item])
        try confirm(library, kept)
        let branchHold = try onlyHold(library)
        XCTAssertTrue(branchHold.isReady)
        try decide(library, branchHold, .discard)
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(Set(resolution.resolves), [kept[0].digest, branch.version.digest])
    }

    /// A R2-4, A R1-6: a departure holds an applied branch and group from the removed Mac. The branch's restrictions
    /// leave its original, and its decision's resolution publishes the cleanup once confirmed; the group returns to
    /// none and its automatic Discard publishes `present` false.
    func testADepartureHoldsAnAppliedBranchAndGroupFromTheRemovedMac() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("departure origin"), branchID = Macs.id("departed branch"), team = Macs.id("departed group")
        let origin = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-a"))
        let branch = try macs.item("B", branchID, ["B": 4], kind: .branch, origin: item, content: Macs.credential(
            "SYNTHETIC-ORIGIN", value: "synthetic-b", permission: .hidden))
        let removedGroup = try group(macs, "B", team, ["B": 2], "SYNTHETIC-DEPARTED")
        XCTAssertEqual(try receive(library, macs, origin, branch, removedGroup), [.applied, .conflict, .applied])
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertTrue(try library.vault.listCredentialGroups().contains("SYNTHETIC-DEPARTED"))
        try await macs.remove("B", by: "A")

        XCTAssertEqual(Set(try withdraw(library, macs)), [branch.version.digest, removedGroup.version.digest])
        XCTAssertEqual(try library.row(id), .ask, "a held branch's restrictions never apply")
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.state(id).holds, [branch.version.digest.rawValue])
        XCTAssertFalse(try library.vault.listCredentialGroups().contains("SYNTHETIC-DEPARTED"))
        let discarded = try XCTUnwrap(try build(library, macs).first { $0.itemID == team })
        XCTAssertFalse(try groupObject(discarded.content).present)
        try assertFresh(discarded, over: [removedGroup.version.vector], macs)

        try decide(library, try onlyHold(library), .keep)
        XCTAssertEqual(try value(library, id), "synthetic-b")
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        try confirm(library, [resolution])
        let cleanup = try XCTUnwrap(try build(library, macs).first { $0.itemID == branchID })
        XCTAssertEqual(cleanup.meaning, .cleanup)
        XCTAssertEqual(Set(cleanup.resolves), [origin.version.digest, branch.version.digest])
        try assertFresh(cleanup, over: [branch.version.vector, resolution.vector], macs)
    }
}
