import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The review of #466 and #467: a change back to its base keeps what it must (a fulfilled Hide, a decision's covering
/// version, a local-only side), a built change an arrival took in is not queued again, Keep the Edit's row takes its
/// state, an automatic resolution keeps a built decision's mark, a covered branch fulfils the Hide, and a pending
/// covering decision closes a collision it covers. Synthetic values only.
extension SyncHeldVersionTests {
    /// #467 Astra R1-1 = Fable R1-2, Fable R2-1: over a confirmed Hidden version, an unhide undone before its build,
    /// or Hidden chosen again, publishes nothing, and the Hide intent is fulfilled, so a later unhide on another Mac
    /// stays.
    func testAnUndoneUnhideOrARepeatedHideOverAConfirmedHiddenVersionIsFulfilled() async throws {
        for undo in [true, false] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("hidden again \(undo)")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
                "SYNTHETIC-HIDDEN-AGAIN", permission: .hidden))), [.applied])
            let id = try credentialID(library, item)
            if undo { try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow) }
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            XCTAssertEqual(try intents(library), [], "undo \(undo): nothing new to publish")
            XCTAssertFalse(try library.state(id).hasHideIntent, "undo \(undo): fulfilled by the confirmed Hidden version")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential(
                "SYNTHETIC-HIDDEN-AGAIN"))), [.applied])
            XCTAssertEqual(try library.row(id), .ask, "undo \(undo): the unhide on another Mac stays")
            XCTAssertEqual(try build(library, macs), [], "undo \(undo): no Hidden published over it")
        }
    }

    /// #467 Fable R1-1 = Astra R1-2: an edit made after Keep and undone before the build leaves Keep's covering
    /// version, whose mark the edit cleared, so exactly one covering version builds.
    func testUndoingAnEditOfAKeptVersionKeepsItsCoveringVersion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("kept then undone")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-KEPT-UNDONE", value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-KEPT-UNDONE", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, first, removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .keep)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-KEPT-UNDONE", value: "synthetic-edit"),
                                                   using: .allow)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-KEPT-UNDONE", value: "synthetic-b"),
                                                   using: .allow)
        XCTAssertEqual(try intents(library).count, 1, "Keep's covering version stays")
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item])
        XCTAssertEqual(try object(built.first?.content).components.first?.value, .text("synthetic-b"))
        try assertFresh(try XCTUnwrap(built.first), over: [removed.version.vector, first.version.vector], macs)
    }

    /// #467 Astra R1-3: an oversized side edited back to its base stays this Mac's local-only side, listed as its
    /// reason says, until the build publishes it as a branch.
    func testALocalOnlySideEditedBackToItsBaseStaysLocalOnly() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE-BACK")
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE-BACK", value: "synthetic-large",
                                                                 privateNotes: notes), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-LARGE-BACK", value: "synthetic-b"))), [.conflict])
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertTrue(try conflict(library).isLocalOnly)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE-BACK", value: "synthetic-value"),
                                                   using: .allow)
        XCTAssertEqual(try intents(library).count, 1, "this Mac's side stays")
        XCTAssertTrue(try conflict(library).isLocalOnly, "listed as its reason says")
        let branch = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertFalse(try conflict(library).isLocalOnly)
    }

    /// #466 Fable R1-3 = Astra R1-1: an arrival that dominates a Hide built over a withdrawn version took it in. It
    /// retires the built Hide, and nothing is queued again.
    func testAnArrivalThatTookInABuiltChangeOverAWithdrawnVersionQueuesNothing() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("built taken in")
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential("SYNTHETIC-TAKEN-IN", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4], content: Macs.credential(
            "SYNTHETIC-TAKEN-IN", value: "synthetic-a")), removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try build(library, macs).first, "built, not confirmed")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let covering = try macs.item("A", item, ["A": 5, "B": 2, "Here": hidden.vector.counter(for: try here(macs))],
                                     content: Macs.credential("SYNTHETIC-TAKEN-IN", value: "synthetic-c", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try intents(library), [], "the Hide it took in is not queued again")
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
        XCTAssertEqual(try library.row(id), .hidden)
    }

    /// #466 Fable R1-1 = Astra R1-4: Keep the Edit moves this Mac's edit to a new item without another branch's cap,
    /// and its row takes the moved state's permission in the same transaction.
    func testKeepTheEditStoresTheMovedStatesPermissionInTheRow() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("moved permission")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-MOVED-ROW"))), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-MOVED-ROW", value: "synthetic-here"),
                                                   using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: nil)), [.conflict])
        try send(library, macs)
        let hiding = try macs.item("B", Macs.id("hiding branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-MOVED-ROW", value: "synthetic-b", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, hiding), [.conflict])
        XCTAssertEqual(try library.row(id), .hidden, "the branch's cap")
        let shown = try XCTUnwrap(try library.vault.syncConflicts().first { $0.kind == .deletedThere })
        try resolve(library, shown, .keepTheEdit)
        XCTAssertEqual(try library.row(id), try library.state(id).effective)
        XCTAssertEqual(try library.row(id), .ask)
    }

    /// #466 Fable R1-4 = Astra R1-6: an automatic resolution over a pending change made on a built decision keeps the
    /// decision's mark, which `waitingSend` carries onto that change.
    func testAnAutomaticResolutionOverABuiltDecisionKeepsItsMark() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("automatic over a built decision")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-BUILT-MARK"))), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let removed = try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential("SYNTHETIC-BUILT-MARK",
                                                                                          value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertEqual(try build(library, macs).count, 1, "the kept version, built and not confirmed")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 9], content: Macs.credential(
            "SYNTHETIC-BUILT-MARK", value: "synthetic-b"))), [.conflict])
        XCTAssertEqual(try build(library, macs).map(\.itemID), [item])
        XCTAssertNil(try record(library, item)?.payload.conflicts, "an automatic resolution")
        let stored = try XCTUnwrap(try library.vault.syncBuiltVersions().first)
        XCTAssertEqual(stored.decision?.held, removed.version.digest.rawValue, "the built decision's mark")
        XCTAssertEqual(stored.decision?.permission, .hidden, "with the person's later Hide in it")
    }

    /// #466 Astra R1-5: a branch that an eligible version of its original covers at the departure was the last
    /// decision, so the Hide intent the original's Hidden version carries is fulfilled.
    func testACoveredBranchWithdrawalFulfilsTheHideIntent() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("covered branch hide")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-COVERED-HIDE"))), [.applied])
        let id = try credentialID(library, item)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", Macs.id("open branch"), ["A": 1, "B": 1], kind: .branch,
                                                               origin: item, content: Macs.credential(
                                                                   "SYNTHETIC-COVERED-HIDE", value: "synthetic-b"))),
                       [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first)
        let here = hidden.vector.counter(for: try self.here(macs))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2, "B": 1, "Here": here], content: Macs.credential(
            "SYNTHETIC-COVERED-HIDE", value: "synthetic-a", permission: .hidden))), [.applied])
        XCTAssertTrue(try library.state(id).hasHideIntent, "the branch is still open")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds(), [], "covered")
        XCTAssertFalse(try library.state(id).hasHideIntent, "the covered branch was the last decision")
    }

    /// #467 Astra R1-9: a collision that a pending covering decision covers closes on the retry, as ignored, with its
    /// reason, and the decision then builds.
    func testAPendingCoveringDecisionClosesACollisionItCovers() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("covered collision")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-COVERED-COLLISION"))), [.applied])
        let id = try credentialID(library, item)
        _ = try library.create("SYNTHETIC-TAKEN-COLLISION", .ask)
        let collision = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-TAKEN-COLLISION"))
        XCTAssertEqual(try receive(library, macs, collision), [.collision])
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 2, "B": 1], content: Macs.credential("SYNTHETIC-COVERED-COLLISION",
                                                                                     value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .discard)
        let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try library.vault.retrySyncCollisions(context: context), [.ignored])
        XCTAssertEqual(try library.vault.syncCollisions(), [])
        XCTAssertFalse(try library.state(id).contains(.collision))
        let built = try build(library, macs).filter { $0.itemID == item }
        XCTAssertEqual(built.count, 1, "the covering decision builds")
        try assertFresh(try XCTUnwrap(built.first), over: [held.version.vector, collision.version.vector], macs)
    }
}
