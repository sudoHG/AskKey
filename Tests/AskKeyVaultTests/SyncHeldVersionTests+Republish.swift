import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the verification of fix round 4 (`f91a4da`): a built permission choice is carried only onto a
/// later change of the permission or recycle state, and a branch that closes publishes nothing more, its
/// republished version included, so no `conflict` reason outlives it. Synthetic values only.
extension SyncHeldVersionTests {
    // MARK: The carried choice

    /// Astra R1-1 = Fable R1-3: a newer permission, carried by a later edit, wins over an older built choice when
    /// Discard publishes the waiting send. Fable's sequence (Allow, then Ask, then an edit) would loosen; Astra's
    /// (Hide, then an unhide, then an edit) would tighten. Either way the covering version takes the row's.
    func testANewerPermissionWinsOverAnOlderBuiltChoice() async throws {
        for older in [CredentialPermission.allowed, .hidden] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("newer choice \(older)")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
                "SYNTHETIC-NEWER"))), [.applied])
            let id = try credentialID(library, item)
            try library.vault.updateCredentialPermission(id: id, permission: older, using: .allow)
            XCTAssertEqual(try build(library, macs).count, 1, "the older choice, built and unconfirmed")
            try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
            _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-NEWER", value: "synthetic-edit"),
                                                       using: .allow)
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                "SYNTHETIC-NEWER", value: "b"))), [.held])
            try decide(library, try onlyHold(library), .discard)
            XCTAssertEqual(try library.row(id), .ask)
            let covering = try XCTUnwrap(try build(library, macs).first)
            XCTAssertEqual(try object(covering.content).permission, .ask, "as the row, over an older \(older)")
            XCTAssertEqual(try object(covering.content).components.first?.value, .text("synthetic-edit"))
        }
    }

    /// Fable R1-4: Keep folds a choice carried past a later recycle, so the kept Allow takes the person's Ask.
    func testKeepFoldsAChoiceCarriedPastALaterRecycle() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("kept choice")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-KEPT-CHOICE", permission: .allowed))), [.applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try build(library, macs).count, 1, "the choice, built and unconfirmed")
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
            "SYNTHETIC-KEPT-CHOICE", value: "b", permission: .allowed))), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertEqual(try library.row(id), .ask, "the person's Ask over the kept Allow")
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item], "folded, no branch")
        let kept = try object(built.first?.content)
        XCTAssertEqual(kept.permission, .ask)
        XCTAssertEqual(kept.components.first?.value, .text("b"))
        XCTAssertNotNil(kept.deletedAt, "with the recycle")
    }

    // MARK: A branch that closes

    /// Astra R1-2 = Fable R1-1: with this Mac's branch still unconfirmed at Keep, the released conflict is not ready
    /// until the republished version is confirmed, so no resolution names the old branch version.
    func testAReleasedUnconfirmedBranchWaitsForItsRepublishedVersion() async throws {
        let (library, macs, item, _, branch) = try await releasedUnconfirmedBranch("SYNTHETIC-WAITS")
        XCTAssertThrowsError(try resolve(library, try conflict(library), .keepTheOthers)) {
            XCTAssertEqual($0 as? SyncResolutionError, .notReady)
        }
        let built = try build(library, macs)
        XCTAssertEqual(Set(built.map(\.itemID)), [item, branch.itemID])
        XCTAssertEqual(try conflict(library).waitsFor, .send, "built, not yet confirmed")
        try confirm(library, built)
        XCTAssertTrue(try conflict(library).isReady)
        try resolve(library, try conflict(library), .keepTheOthers)
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.resolution])
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.cleanup])
        try assertSettled(library, macs, item: item, branch: branch.itemID)
    }

    /// Fable R1-1 = Astra R1-3: a remote cleanup that closes the released branch before the build retires its
    /// republish, so the build publishes only the kept version and no reason is left.
    func testARemoteCleanupBeforeTheBuildRetiresTheRepublish() async throws {
        let (library, macs, item, side, branch) = try await releasedUnconfirmedBranch("SYNTHETIC-CLEANED")
        XCTAssertEqual(try receive(library, macs, try cleanup(macs, of: branch, side: side, item: item)), [.closedBranch])
        XCTAssertEqual(try sendsDue(library, for: branch.itemID), 0, "the unconfirmed branch version is retired too")
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item], "no republish of a closed branch")
        try confirm(library, built)
        try assertSettled(library, macs, item: item, branch: branch.itemID)
    }

    /// Astra R2-1: a remote cleanup after the republished version is built, before its confirmation, takes it out
    /// of the send queue.
    func testARemoteCleanupAfterTheBuildRetiresTheBuiltRepublish() async throws {
        let (library, macs, item, side, branch) = try await releasedUnconfirmedBranch("SYNTHETIC-RETIRED")
        let built = try build(library, macs)
        XCTAssertEqual(try sendsDue(library, for: branch.itemID), 1, "the republished version is due")
        XCTAssertEqual(try receive(library, macs, try cleanup(macs, of: branch, side: side, item: item)), [.closedBranch])
        XCTAssertEqual(try sendsDue(library, for: branch.itemID), 0)
        try confirm(library, built.filter { $0.itemID == item })
        try assertSettled(library, macs, item: item, branch: branch.itemID)
    }

    /// Fable R1-1, sequence B: another Mac's resolution naming the released branch, before the build, closes it
    /// and retires its republish and its unconfirmed version. What remains is an ordinary conflict between that
    /// resolution and the kept version, which settles as any does.
    func testARemoteResolutionNamingTheReleasedBranchRetiresItsRepublish() async throws {
        let (library, macs, item, side, branch) = try await releasedUnconfirmedBranch("SYNTHETIC-NAMED")
        let here = branch.vector.counter(for: try self.here(macs))
        let resolution = try macs.item("A", item, ["A": 4, "B": 2, "Here": here], resolves: [side.version.digest, branch.digest],
                                       content: Macs.credential("SYNTHETIC-NAMED", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, resolution), [.conflict], "with the kept version, as any edit would")
        XCTAssertEqual(try sendsDue(library, for: branch.itemID), 0)
        XCTAssertEqual(try library.vault.syncConflicts().map(\.source), [resolution.version.digest.rawValue])
        XCTAssertFalse(try send(library, macs).contains { $0.itemID == branch.itemID }, "no republish")
        try resolve(library, try conflict(library), .keepTheOthers)
        var rounds = 0
        while try !send(library, macs).isEmpty, rounds < 5 { rounds += 1 }
        try assertSettled(library, macs, item: item, branch: branch.itemID)
    }

    /// Fix round 5: this Mac's own resolution of a kept branch built and not yet confirmed keeps that version due,
    /// since the resolution names it and its cleanup waits for it, so nothing is stranded.
    func testResolvingAKeptBranchBeforeItsConfirmationKeepsWhatTheResolutionNames() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("resolved early")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-EARLY"))), [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-EARLY", value: "synthetic-here"), using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential(
            "SYNTHETIC-EARLY", value: "synthetic-b"))), [.held])
        try decide(library, try onlyHold(library), .keep)
        let built = try build(library, macs)
        let branch = try XCTUnwrap(built.first { $0.kind == .branch })
        XCTAssertTrue(try conflict(library).isReady, "an ordinary kept branch is ready once built")
        try resolve(library, try conflict(library), .keepThisMacs)
        XCTAssertEqual(try sendsDue(library, for: branch.itemID), 1, "the version the resolution names")
        try confirm(library, built)
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.resolution])
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.cleanup])
        try assertSettled(library, macs, item: item, branch: branch.itemID)
    }

    // MARK: Helpers

    /// This Mac's branch for its edit, built and not confirmed; B is removed, and Keep releases the branch.
    private func releasedUnconfirmedBranch(_ name: String) async throws
        -> (SyncPermissionLibrary, Macs, SyncID, SyncInboundItem, SyncItemVersion) {
        let (library, macs) = try await makeMember()
        let item = Macs.id(name)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(name))),
                       [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: name, value: "synthetic-here"), using: .allow)
        let side = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, side), [.conflict])
        let branch = try XCTUnwrap(try build(library, macs).first { $0.kind == .branch }, "built, not confirmed")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .keep)
        XCTAssertFalse(try conflict(library).isReady, "until the republished version is confirmed")
        return (library, macs, item, side, branch)
    }

    /// A's cleanup of this Mac's branch, resolving it against B's side.
    private func cleanup(_ macs: Macs, of branch: SyncItemVersion, side: SyncInboundItem, item: SyncID) throws
        -> SyncInboundItem {
        let here = branch.vector.counter(for: try self.here(macs))
        return try macs.item("A", branch.itemID, ["A": 5, "B": 2, "Here": here], kind: .branch, origin: item,
                             resolves: [side.version.digest, branch.digest], content: nil)
    }

    /// The versions of `itemID` due to send.
    private func sendsDue(_ library: SyncPermissionLibrary, for itemID: SyncID) throws -> Int {
        try library.vault.syncSendsDue().filter { try $0.version().itemID == itemID }.count
    }

    /// No `conflict` reason is left, nothing of the branch is due, and an ordinary edit is accepted and built.
    private func assertSettled(_ library: SyncPermissionLibrary, _ macs: Macs, item: SyncID, branch: SyncID,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).reasons.filter { $0.kind == .conflict }, [], file: file, line: line)
        XCTAssertEqual(try library.vault.syncConflicts(), [], file: file, line: line)
        XCTAssertEqual(try sendsDue(library, for: branch), 0, file: file, line: line)
        XCTAssertNil(try library.store.readSyncTables { try $0.heldPlan(branchID: branch) }, file: file, line: line)
        let name = try object(try XCTUnwrap(try record(library, item)?.payload.applied).version().content).name
        _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-later"), using: .allow)
        let later = try build(library, macs)
        XCTAssertEqual(later.map(\.itemID), [item], file: file, line: line)
        XCTAssertEqual(try object(later.first?.content).components.first?.value, .text("synthetic-later"),
                       file: file, line: line)
    }
}
