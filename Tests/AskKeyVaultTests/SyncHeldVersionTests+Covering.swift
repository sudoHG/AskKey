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
        // The Hide pending, or built over B's version and not confirmed, which covers no more than a pending one.
        for isBuilt in [false, true] {
            let label = "built: \(isBuilt)"
            let (library, macs) = try await makeMember()
            let item = Macs.id("covering collision \(isBuilt)")
            let (removed, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-COVERING-SIDE")
            if isBuilt { XCTAssertEqual(try build(library, macs).count, 1) }
            try library.create("SYNTHETIC-COVERING-SIDE-TAKEN", .ask)
            let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
                "SYNTHETIC-COVERING-SIDE-TAKEN", value: "synthetic-c"))
            XCTAssertEqual(try receive(library, macs, covering), [.conflict], label)
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            let hold = try onlyHold(library)
            XCTAssertEqual(hold.digest, removed.version.digest, label)
            XCTAssertTrue(hold.isWithdrawn, label)
            XCTAssertEqual(try library.state(id).holds, [removed.version.digest.rawValue], label)
            XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn, .collision], label)
            XCTAssertFalse(try build(library, macs).contains { $0.itemID == item }, "\(label): B's content waits")

            let rename: () throws -> Void = {
                try library.vault.resolveSyncCollision(itemID: item, digest: covering.version.digest,
                                                       choice: .rename("SYNTHETIC-COVERING-SIDE-RENAMED"),
                                                       renameSuffix: { "(from A \($0))" }, using: .allow)
            }
            XCTAssertThrowsError(try rename(), label) { XCTAssertEqual($0 as? SyncResolutionError, .notReady) }
            XCTAssertEqual(try library.vault.syncCollisions().map(\.waitsFor),
                           [.heldVersion(admission: removed.version.writerAdmission, macName: nil)], label)
            try decide(library, hold, .discard)
            XCTAssertEqual(try value(library, id), "synthetic-a", "\(label): back to its fallback")
            try rename()
            XCTAssertEqual(try library.vault.syncHolds(), [], label)
            XCTAssertEqual(try library.state(id).reasons, [], label)
            let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, label)
            XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-c"), label)
            XCTAssertEqual(try object(published.content).permission, .hidden, label)
            XCTAssertEqual(published.vector.compare(covering.version.vector), .dominates, label)
            XCTAssertEqual(published.vector.compare(removed.version.vector), .dominates, label)
        }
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

    /// B's branch, whose hold a side covered that then becomes a collision. Its hold opens again on the original, unless a
    /// cleanup or a resolution closed the branch or the original's applied version covers it too.
    func testABranchHoldFollowsTheSideThatCoveredIt() async throws {
        for (index, stillCovered) in ["", "cleanup", "resolution", "applied"].enumerated() {
            let (library, macs) = try await makeMember()
            let item = Macs.id("branch and side \(index)"), name = "SYNTHETIC-BRANCH-SIDE", taken = "SYNTHETIC-BRANCH-SIDE-TAKEN"
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(name))), [.applied])
            let id = try credentialID(library, item)
            let branch = try macs.item("B", Macs.id("covered branch \(index)"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                       content: Macs.credential(name, value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, branch), [.conflict])
            if stillCovered == "applied" {
                XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2, "B": 1], content: Macs.credential(
                    name, value: "synthetic-applied"))), [.applied])
            }
            // This Mac's branch from an edit, met by A's side.
            try library.store.writeSyncTables { tables in
                let applied = try XCTUnwrap(tables.itemRecord(item)?.payload.applied?.version())
                try tables.saveIntent(SyncIntent(itemID: item.rawValue, kind: SyncItemKind.credential.rawValue, credentialID: id,
                                                 base: SyncVersionReference(applied), action: .update,
                                                 revision: Macs.credential(name, value: "synthetic-local")))
            }
            var side = try macs.item("A", item, ["A": 3, "B": 1], content: Macs.credential(taken, value: "synthetic-c"))
            XCTAssertEqual(try receive(library, macs, side), [.conflict])
            let own = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch }, stillCovered)
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            XCTAssertEqual(try library.vault.syncHolds(), [], "\(stillCovered): the side covers it")
            if stillCovered == "cleanup" {
                XCTAssertEqual(try receive(library, macs, try macs.item(
                    "A", branch.version.itemID, ["A": 4, "B": 1], kind: .branch, origin: item,
                    resolves: [branch.version.digest, side.version.digest], content: nil)), [.closedBranch])
            } else if stillCovered == "resolution" {
                side = try macs.item("A", item, ["A": 4, "B": 1], resolves: [side.version.digest, branch.version.digest],
                                     content: Macs.credential(taken, value: "synthetic-c"))
                XCTAssertEqual(try receive(library, macs, side), [.conflict])
            }
            try library.create(taken, .ask)
            XCTAssertEqual(try receive(library, macs, try macs.item(
                "A", own.itemID, ["A": 5, "B": 1, "Here": own.vector.counter(for: try here(macs))], kind: .branch, origin: item,
                resolves: [own.digest, side.version.digest], content: nil)), [.closedBranch])
            XCTAssertEqual(try library.vault.syncCollisions().map(\.digest), [side.version.digest], stillCovered)
            let expected = stillCovered.isEmpty ? [branch.version.digest] : []
            XCTAssertEqual(try library.vault.syncHolds().map(\.digest), expected, stillCovered)
            XCTAssertEqual(try library.state(id).holds, expected.map(\.rawValue), stillCovered)
            XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.collision], stillCovered)
        }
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
    /// Where A unhid the credential too, the Hide, never confirmed, is still outstanding, so the version that publishes
    /// the recycle carries Hidden, a frozen Mac's restriction-only one included (#477 Neon R1-1).
    func testAnArrivalThatTookInTheBuiltChangeMovesOnlyWhatFollowedIt() async throws {
        for (permission, frozen) in [(CredentialPermission.hidden, false), (.allowed, false), (.allowed, true)] {
            let label = "\(permission), frozen \(frozen)"
            let (library, macs) = try await makeMember()
            let item = Macs.id("split change taken in")
            let (_, id) = try hiddenOverB(library, macs, item, "SYNTHETIC-SPLIT-TAKEN")
            let hide = try XCTUnwrap(try build(library, macs).first, label)
            try library.vault.deleteTextCredential(id: id, using: .allow)
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            let covering = try macs.item(
                "A", item, ["A": 5, "B": 2, "Here": hide.vector.counter(for: try here(macs))],
                content: Macs.credential("SYNTHETIC-SPLIT-TAKEN", value: "synthetic-c", permission: permission))
            XCTAssertEqual(try receive(library, macs, covering), [.applied], label)
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [], label)
            XCTAssertNotNil(try stored(library, id).deletedAt, label)
            XCTAssertEqual(try intent(library, credential: id).base?.digest, covering.version.digest.rawValue, label)
            XCTAssertEqual(try library.row(id), .hidden, label)
            XCTAssertTrue(try library.state(id).hasHideIntent, label)
            let built = try build(library, macs, frozen: frozen)
            XCTAssertEqual(built.map(\.itemID), [item], label)
            XCTAssertEqual(try object(built.first?.content).permission, .hidden, label)
            XCTAssertNotNil(try object(built.first?.content).deletedAt, label)
        }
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
