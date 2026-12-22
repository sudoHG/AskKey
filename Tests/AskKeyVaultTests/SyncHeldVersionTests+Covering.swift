import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What the reviews of #466 left on covering moves: a covering side that becomes a collision, a change split between
/// a built version and a pending intent, a closed own branch, and a build before the move. Synthetic values only.
extension SyncHeldVersionTests {
    /// B's version applied over A's, then withdrawn by B's removal, with this Mac's Hide made over it.
    private func hiddenOverB(_ library: SyncPermissionLibrary, _ macs: Macs, _ item: SyncID, _ name: String) throws
        -> (removed: SyncInboundItem, id: String) {
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4], content: Macs.credential(
            name, value: "synthetic-a")), removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        return (removed, id)
    }

    /// #466 Fable R2-1 with Astra R1-2, Astra R2-2: the covering side a withdrawal offers again meets a held name.
    /// Nothing accepted here covers B's version any more, so its hold opens again and the credential is withdrawn. The
    /// collision waits for the hold; once Discard decided it, Rename publishes A's content over both.
    func testACoveringSideThatBecomesACollisionOpensTheHoldAgain() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("covering collision")
        let (removed, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-COVERING-SIDE")
        try library.create("SYNTHETIC-COVERING-SIDE-TAKEN", .ask)
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-COVERING-SIDE-TAKEN", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.conflict])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.digest, removed.version.digest)
        XCTAssertTrue(hold.isWithdrawn)
        XCTAssertEqual(try library.state(id).holds, [removed.version.digest.rawValue])
        XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn, .collision])
        XCTAssertFalse(try build(library, macs).contains { $0.itemID == item }, "B's content waits for the decision")

        let rename: () throws -> Void = {
            try library.vault.resolveSyncCollision(itemID: item, digest: covering.version.digest,
                                                   choice: .rename("SYNTHETIC-COVERING-SIDE-RENAMED"),
                                                   renameSuffix: { "(from A \($0))" }, using: .allow)
        }
        XCTAssertThrowsError(try rename()) { XCTAssertEqual($0 as? SyncResolutionError, .notReady) }
        try decide(library, hold, .discard)
        XCTAssertEqual(try value(library, id), "synthetic-a", "back to its fallback")
        try rename()
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.state(id).reasons, [])
        let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-c"))
        XCTAssertEqual(try object(published.content).permission, .hidden)
        XCTAssertEqual(published.vector.compare(covering.version.vector), .dominates)
        XCTAssertEqual(published.vector.compare(removed.version.vector), .dominates)
    }

    /// The hold was covered by an earlier side that the one now colliding replaced. With no Hide here, only the
    /// `withdrawn` reason keeps B's content from an agent.
    func testACoveringSideThatReplacedAnotherOpensTheHoldAgain() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("replaced covering side"), name = "SYNTHETIC-REPLACED-SIDE", taken = "SYNTHETIC-REPLACED-TAKEN"
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, removed), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-local"), using: .allow)
        try library.create(taken, .ask)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            taken, value: "synthetic-c"))), [.conflict])
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds(), [], "covered by the first side")
        let covering = try macs.item("A", item, ["A": 6, "B": 2], content: Macs.credential(taken, value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.conflict])
        // A's cleanup of this Mac's branch, before its resolution: the side is offered again and meets the held name.
        XCTAssertEqual(try receive(library, macs, try macs.item(
            "A", branch.itemID, ["A": 7, "B": 2, "Here": branch.vector.counter(for: try here(macs))], kind: .branch,
            origin: item, resolves: [covering.version.digest, branch.digest], content: nil)), [.closedBranch])
        XCTAssertEqual(try library.vault.syncCollisions().map(\.digest), [covering.version.digest])
        XCTAssertEqual(try onlyHold(library).digest, removed.version.digest)
        XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn, .collision])
        XCTAssertEqual(try agent(library, named: name), .unavailable, "B's withdrawn content")
    }

    /// With another accepted side that covers B's version, the hold stays closed, now covered by that side.
    func testACoveringSideThatBecomesACollisionLeavesTheHoldToAnotherCoveringSide() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let item = Macs.id("two covering sides")
        let (removed, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-TWO-SIDES")
        try library.create("SYNTHETIC-TWO-SIDES-TAKEN", .ask)
        let other = try macs.item("C", item, ["A": 4, "B": 2, "C": 1], content: Macs.credential(
            "SYNTHETIC-TWO-SIDES-TAKEN", value: "synthetic-other"))
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-TWO-SIDES-TAKEN", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering, other), [.conflict, .conflict])
        try await macs.remove("B", by: "A")
        try library.vault.withdrawSyncVersions(context: macs.context(
            frozen: true, excluded: try library.vault.syncHeldDigests(), here: "Here"))
        let coveringRef = try library.store.readSyncTables {
            try $0.heldRow(itemID: item, digest: removed.version.digest)?.arrival.covering?.digest
        }
        let first = coveringRef == covering.version.digest.rawValue ? covering : other
        XCTAssertEqual(try receive(library, macs, first), [.collision])
        XCTAssertEqual(try library.vault.syncHolds(), [], "the other side still covers it")
        XCTAssertFalse(try library.state(id).reasons.map(\.kind).contains(.withdrawn))
        let now = try library.store.readSyncTables {
            try $0.heldRow(itemID: item, digest: removed.version.digest)?.arrival.covering?.digest
        }
        XCTAssertEqual(now, (first.version.digest == covering.version.digest ? other : covering).version.digest.rawValue)
    }

    /// #466 Astra R1-3 with Fable R2-2: a Hide built over B's version and a recycle made after that build are one
    /// change. A's covering version applies over both, and one intent moves onto it.
    func testAChangeMadeOverABuiltChangeMovesWithIt() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("split change")
        let (_, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-SPLIT-CHANGE")
        XCTAssertEqual(try build(library, macs).count, 1, "the Hide, built and not confirmed")
        try library.vault.deleteTextCredential(id: id, using: .allow)
        XCTAssertNotNil(try library.vault.syncPendingIntents().first, "the recycle, after that build")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-SPLIT-CHANGE", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertNotNil(try stored(library, id).deletedAt, "the recycle stays")
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        let moved = try intent(library, credential: id)
        XCTAssertEqual(moved.base?.digest, covering.version.digest.rawValue)
        let published = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-c"))
        XCTAssertEqual(try object(published.content).permission, .hidden)
        XCTAssertNotNil(try object(published.content).deletedAt)
    }

    /// A's covering version that took the built Hide in, with a recycle made after that build: only the recycle moves.
    func testAnArrivalThatTookInTheBuiltChangeMovesOnlyWhatFollowedIt() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("split change taken in")
        let (_, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-SPLIT-TAKEN")
        let hide = try XCTUnwrap(try build(library, macs).first)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let covering = try macs.item("A", item, ["A": 5, "B": 2, "Here": hide.vector.counter(for: try here(macs))],
                                     content: Macs.credential("SYNTHETIC-SPLIT-TAKEN", value: "synthetic-c", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
        XCTAssertNotNil(try stored(library, id).deletedAt)
        XCTAssertEqual(try intent(library, credential: id).base?.digest, covering.version.digest.rawValue)
        XCTAssertEqual(try library.row(id), .hidden)
    }

    /// #466 Fable R1-2: after a withdrawal while frozen, a build before the covering move is due signs no branch: it
    /// would carry B's withdrawn content.
    func testABuildBeforeACoveringMoveMakesNoBranch() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("build before the move")
        let (_, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-BEFORE-MOVE")
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-BEFORE-MOVE", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.conflict])
        try await macs.remove("B", by: "A")
        try library.vault.withdrawSyncVersions(context: macs.context(
            frozen: true, excluded: try library.vault.syncHeldDigests(), here: "Here"))
        XCTAssertEqual(try build(library, macs), [], "the move comes first")
        XCTAssertNil(try record(library, item)?.payload.ownBranch)
        try library.vault.retrySyncCoveringMoves(context: macs.context(
            excluded: try library.vault.syncHeldDigests(), here: "Here"))
        XCTAssertEqual(try value(library, id), "synthetic-c")
        let moved = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(moved.itemID, item)
        XCTAssertEqual(try object(moved.content).components.first?.value, .text("synthetic-c"))
    }
}
