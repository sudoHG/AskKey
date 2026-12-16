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

    /// Astra R1-2: a binding that a collision's Rename creates takes the undecided hold of a branch held before it, so
    /// no Hide is fulfilled while that hold is open.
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
            "SYNTHETIC-TAKEN-BINDING", permission: .hidden))), [.collision])
        let collision = try XCTUnwrap(try library.vault.syncCollisions().first)
        try library.vault.resolveSyncCollision(itemID: item, digest: collision.digest,
                                               choice: .rename("SYNTHETIC-RENAMED-BINDING"),
                                               renameSuffix: { "(from A \($0))" }, using: .allow)
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).holds, [branch.version.digest.rawValue], "the branch's hold")
        try send(library, macs)
        XCTAssertEqual(try library.vault.syncHolds().count, 1, "still open")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertTrue(try library.state(id).hasHideIntent, "a hold is open")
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
