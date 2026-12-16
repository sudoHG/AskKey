import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The Hide intent's fulfilment boundary, from the verification of #467's fix round: no site fulfils it while a
/// version built here awaits confirmation, an intent is pending, a decision is open or a frozen successor waits, and
/// a binding a collision's choice creates takes the item's holds. Synthetic values only.
extension SyncHeldVersionTests {
    /// Astra R1-1 = Fable R1-2: an automatic resolution publishing Allow is built and not confirmed when the person
    /// hides the credential. B's branch, covered by that resolution, leaves at B's removal: the Hide stays to publish,
    /// and is fulfilled only once its own version is confirmed.
    func testACoveredBranchWithdrawalKeepsAHideAnUnconfirmedResolutionWouldLose() async throws {
        let (library, macs, item, id, _, _, resolution) = try await unconfirmedAllowResolution("SYNTHETIC-WITHDRAWN-HIDE")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds(), [], "covered by the unconfirmed resolution")
        XCTAssertTrue(try library.state(id).hasHideIntent, "the Hide is still to publish")
        try confirm(library, [resolution])
        XCTAssertTrue(try library.state(id).hasHideIntent)
        let hidden = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(hidden.content).permission, .hidden)
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled once the Hide is confirmed")
    }

    /// Fable R2-2: the same sequence, with the branch's cleanup arriving before any resolution naming it. The cleanup
    /// closes the last decision, and the Hide still stays to publish.
    func testACleanupClosingTheLastDecisionKeepsAHideAnUnconfirmedResolutionWouldLose() async throws {
        let (library, macs, item, id, first, branch, _) = try await unconfirmedAllowResolution("SYNTHETIC-CLEANED-HIDE")
        let cleanup = try macs.item("A", branch.version.itemID, ["A": 5, "B": 1], kind: .branch, origin: item,
                                    resolves: [first.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertTrue(try library.state(id).hasHideIntent, "the Hide is still to publish")
    }

    /// A pending edit keeps the Hide outstanding when a cleanup closes the last decision over a Hidden applied version:
    /// what this Mac publishes next is that edit, not the applied version.
    func testAPendingEditKeepsTheHideOutstandingThroughACleanup() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("pending edit hide")
        let first = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-PENDING-HIDE", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-PENDING-HIDE", value: "synthetic-edit",
                                                                 permission: .hidden), using: .allow)
        let branch = try macs.item("B", Macs.id("pending edit branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-PENDING-HIDE", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intents(library).count, 1, "the edit, pending")
        let cleanup = try macs.item("A", branch.version.itemID, ["A": 5, "B": 1], kind: .branch, origin: item,
                                    resolves: [first.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertTrue(try library.state(id).hasHideIntent, "an intent is pending")
    }

    /// Fable R1-1: Hidden chosen again over a Hidden edit built here and not confirmed publishes nothing new, and the
    /// Hide stays outstanding until that version is confirmed.
    func testARepeatedHideOverAnUnconfirmedBuildStaysOutstanding() async throws {
        let (library, macs) = try await makeMember()
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-HIDDEN-BUILT", permission: .hidden)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-HIDDEN-BUILT", value: "synthetic-edit",
                                                                 permission: .hidden), using: .allow)
        let edit = try XCTUnwrap(try build(library, macs).first, "built, not confirmed")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intents(library), [])
        XCTAssertTrue(try library.state(id).hasHideIntent, "a version built here awaits confirmation")
        try confirm(library, [edit])
        XCTAssertFalse(try library.state(id).hasHideIntent, "its confirmation fulfils it")
    }

    /// Fable R2-1: while frozen, an unhide from B applies only its restriction. Hidden chosen again afterwards stays
    /// outstanding, since the applied version is not current, so the Hide outlives B's unhide at the thaw.
    func testAHideWhileAFrozenSuccessorWaitsStaysOutstanding() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-FROZEN-HIDE", permission: .hidden)
        let unhide = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential("SYNTHETIC-FROZEN-HIDE"))
        XCTAssertEqual(try receive(library, macs, unhide, frozen: true), [.restricted])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertTrue(try library.state(id).hasHideIntent, "B's unhide waits for the thaw")
        XCTAssertEqual(try receive(library, macs, unhide), [.applied])
        XCTAssertEqual(try library.row(id), .hidden, "the later Hide stays")
    }

    /// Astra R1-2, with #467's verification (Fable R1-4, Astra R1-4): a binding that a collision's Rename creates takes
    /// the undecided hold of a branch held before it. The rename itself is built and confirmed; an edit is refused
    /// while the hold is open; and a Hide stays outstanding through the confirmation of its restriction-only version,
    /// the site that reads only the binding's own state.
    func testABindingACollisionChoiceCreatesTakesTheItemsHolds() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("collision binding hold")
        _ = try library.create("SYNTHETIC-TAKEN-BINDING", .ask)
        try await macs.remove("B", by: "A")
        let branch = try macs.item("B", Macs.id("held before binding"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-TAKEN-BINDING", value: "synthetic-b",
                                                            permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.held])
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN-BINDING"))), [.collision])
        let collision = try XCTUnwrap(try library.vault.syncCollisions().first)
        try library.vault.resolveSyncCollision(itemID: item, digest: collision.digest,
                                               choice: .rename("SYNTHETIC-RENAMED-BINDING"),
                                               renameSuffix: { "(from A \($0))" }, using: .allow)
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).holds, [branch.version.digest.rawValue], "the branch's hold")
        XCTAssertTrue(try send(library, macs).contains { $0.itemID == item }, "the rename, built and confirmed")
        XCTAssertFalse(try intents(library).contains { $0.credentialID == id })
        XCTAssertEqual(try library.vault.syncHolds().count, 1, "still open")
        assertRefused(_ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-RENAMED-BINDING",
                                                                               value: "synthetic-edit"), using: .allow),
                      "an edit while the hold is open")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first { $0.itemID == item }, "a restriction-only Hide")
        XCTAssertEqual(try object(hidden.content).permission, .hidden)
        XCTAssertTrue(try library.state(id).hasHideIntent, "a hold is open")
    }

    /// #467 Fable R1-1, at the covered-hold site: a cleanup that covers a branch version held from B closes the last
    /// decision before its resolution has applied here. The applied Hidden version does not dominate that branch, so
    /// the intent is left for the resolution, and a non-Hidden resolution gets Hidden published over it.
    func testACleanupCoveringAHeldBranchLeavesTheHideIntentForTheResolution() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("cleanup covers held branch")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-COVERED-BY-CLEANUP"))), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let branch = try macs.item("B", Macs.id("held branch covered by cleanup"), ["A": 1, "B": 1], kind: .branch,
                                   origin: item, content: Macs.credential("SYNTHETIC-COVERED-BY-CLEANUP", value: "synthetic-b",
                                                                          permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.held])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
        XCTAssertTrue(try library.state(id).hasHideIntent, "the held branch is open")
        let here = restriction.vector.counter(for: try self.here(macs))
        let resolves = [restriction.digest, branch.version.digest]
        let resolution = try macs.item("A", item, ["A": 2, "B": 1, "Here": here], resolves: resolves,
                                       content: Macs.credential("SYNTHETIC-COVERED-BY-CLEANUP", value: "synthetic-b",
                                                                permission: .allowed))
        let cleanup = try macs.item("A", branch.version.itemID, ["A": 3, "B": 1, "Here": here], kind: .branch,
                                    origin: item, resolves: resolves, content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try library.vault.syncHolds(), [], "covered by the cleanup")
        XCTAssertTrue(try library.state(id).hasHideIntent, "left for the resolution")
        XCTAssertEqual(try receive(library, macs, resolution), [.applied])
        XCTAssertEqual(try library.row(id), .hidden)
        let hidden = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(hidden.content).permission, .hidden, "Hidden published over the resolution")
    }

    /// #467 Fable R1-6: a binding that a collision's Rename creates takes the `collision` reason of another collision
    /// of its item that stays open, as a row an apply creates does.
    func testABindingACollisionChoiceCreatesTakesTheItemsOtherCollisions() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("two collisions")
        _ = try library.create("SYNTHETIC-TAKEN-TWICE", .ask)
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-TAKEN-TWICE"))
        let second = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-TAKEN-TWICE", value: "synthetic-b",
                                                                                 permission: .hidden))
        XCTAssertEqual(try receive(library, macs, first, second), [.collision, .collision])
        try library.vault.resolveSyncCollision(itemID: item, digest: first.version.digest,
                                               choice: .rename("SYNTHETIC-RENAMED-ONE"),
                                               renameSuffix: { "(from A \($0))" }, using: .allow)
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).reasons, [.collision(source: second.version.digest.rawValue, cap: .hidden)])
        XCTAssertEqual(try library.row(id), .hidden, "the other collision's cap")
    }

    /// #467 Fable R2-1: Hidden chosen again while an unrelated held row does not read. The row counts as an open
    /// decision, so the person's Hide is taken and stays outstanding instead of failing.
    func testARepeatedHideSurvivesAnUnrelatedRowThatDoesNotRead() async throws {
        let (library, macs) = try await makeMember()
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-UNREAD-ROW", permission: .hidden)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", Macs.id("unrelated held"), ["B": 3],
                                                               content: Macs.credential("SYNTHETIC-UNRELATED"))), [.held])
        try await library.store.db.write { try $0.execute(sql: #"UPDATE "sync_held" SET "sealed" = x'00'"#) }
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertTrue(try library.state(id).hasHideIntent, "taken, and left outstanding")
    }

    /// #467 Astra R1-2 = Fable R1-5: Discard of a held cleanup, for a branch this Mac never received, closes the last
    /// decision over a confirmed Hidden version, so the Hide intent is fulfilled and a later unhide stays.
    func testDiscardingAHeldCleanupFulfilsTheHideIntent() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("held cleanup hide")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-CLEANUP-HIDE", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item(
            "B", Macs.id("never received"), ["A": 1, "B": 2], kind: .branch, origin: item,
            resolves: [first.version.digest, Macs.digest("unseen branch version")], content: nil)), [.held])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertTrue(try library.state(id).hasHideIntent, "the cleanup's hold is open")
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.kind, .cleanup)
        try decide(library, hold, .discard)
        XCTAssertFalse(try library.state(id).hasHideIntent, "the hold was the last decision")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: Macs.credential(
            "SYNTHETIC-CLEANUP-HIDE"))), [.applied])
        XCTAssertEqual(try library.row(id), .ask, "a later unhide stays")
        XCTAssertEqual(try build(library, macs), [])
    }

    // MARK: Helpers

    /// Hidden `{A:2}` applied, an unsent Allow, B's branch, and A's identical Allow version, which builds as an
    /// automatic resolution left unconfirmed; then the person hides the credential.
    private func unconfirmedAllowResolution(_ name: String) async throws
        -> (SyncPermissionLibrary, Macs, SyncID, String, SyncInboundItem, SyncInboundItem, SyncItemVersion) {
        let (library, macs) = try await makeMember()
        let item = Macs.id(name)
        let first = try macs.item("A", item, ["A": 2], content: Macs.credential(name, permission: .hidden))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        let branch = try macs.item("B", Macs.id("\(name) branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4, "B": 1], content: Macs.credential(
            name, permission: .allowed))), [.conflict])
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "built, not confirmed")
        XCTAssertNil(try record(library, item)?.payload.conflicts, "an automatic resolution")
        XCTAssertEqual(try object(resolution.content).permission, .allowed)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intents(library).count, 1, "the Hide, pending")
        return (library, macs, item, id, first, branch, resolution)
    }
}
