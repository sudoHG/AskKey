import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the cross-review of #462 on the resolution side: several decisions on one original, positive
/// confirmation before a cleanup, delayed confirmations, restores, collisions, names and stale choices. Exact
/// vectors throughout. Synthetic values only.
extension SyncResolutionTests {
    /// The original at {B: 1} and an arrived branch from A.
    private func arrivedBranch(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String,
                               branch label: String = "branch") throws -> (remote: SyncInboundItem, branch: SyncInboundItem, id: String) {
        let (remote, id) = try remoteCredential(library, macs, name)
        let branch = try macs.item("A", Macs.id("\(label) \(name)"), ["A": 1, "B": 1], kind: .branch,
                                   origin: remote.version.itemID, content: Macs.credential(name, value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        return (remote, branch, id)
    }

    // MARK: Several decisions on one original (Fable R1-7, Astra R1-5)

    /// Two branches of one original, decided in turn across a restart: each resolution builds on the one before, every
    /// obligation stays, and each cleanup follows a confirmed version that covers its resolution. The second one need not
    /// wait for the first: it replaces that, with a pair of its own.
    func testTwoBranchesOfOneOriginalAreResolvedInTurnAcrossARestart() async throws {
        for confirmsFirst in [true, false] {
            let label = "confirms first: \(confirmsFirst)"
            let (library, macs) = try await makeMember()
            let (remote, first, id) = try arrivedBranch(library, macs, "SYNTHETIC-TWO")
            let item = remote.version.itemID
            let second = try macs.item("B", Macs.id("second branch"), ["B": 2], kind: .branch, origin: item,
                                       content: Macs.credential("SYNTHETIC-TWO", value: "synthetic-b2"))
            XCTAssertEqual(try receive(library, macs, second), [.conflict])
            try resolve(library, try conflict(library, source: first.version.itemID.rawValue), .keepThisMacs)
            let waiting = try conflict(library, source: second.version.itemID.rawValue)
            XCTAssertEqual(waiting.waitsFor, .send, "the first resolution is unsent")
            XCTAssertThrowsError(try resolve(library, waiting, .keepTheOthers)) {
                XCTAssertEqual($0 as? SyncResolutionError, .notReady)
            }
            let firstResolution = try XCTUnwrap(try build(library, macs).first)
            XCTAssertEqual(firstResolution.itemID, item, "it builds while the second branch stays open")
            XCTAssertEqual(firstResolution.resolves, [remote.version.digest, first.version.digest].sorted())
            try assertFresh(firstResolution, over: [remote.version.vector, first.version.vector], macs)

            try restart(library)
            try resolve(library, try conflict(library, source: second.version.itemID.rawValue), .keepTheOthers)
            XCTAssertEqual(try value(library, id), "synthetic-b2")
            var cleanups: [SyncItemVersion] = []
            if confirmsFirst {
                try confirm(library, [firstResolution])
                cleanups = try build(library, macs)
                XCTAssertEqual(cleanups.map(\.itemID), [first.version.itemID], label)
                try assertFresh(cleanups[0], over: [first.version.vector, firstResolution.vector], macs)
            }

            try restart(library)
            let built = try build(library, macs)
            XCTAssertEqual(built.map(\.itemID), [item], "no cleanup before a resolution is confirmed")
            let secondResolution = try XCTUnwrap(built.first)
            XCTAssertEqual(secondResolution.resolves, [firstResolution.digest, second.version.digest].sorted())
            try assertFresh(secondResolution, over: [firstResolution.vector, second.version.vector], macs)
            XCTAssertEqual(try library.vault.syncBuiltVersions().map { try $0.version().digest },
                           (cleanups + [secondResolution]).map(\.digest), label)
            try confirm(library, cleanups + [secondResolution])
            while let next = try build(library, macs).first {
                cleanups.append(next)
                // Astra R1-10, Fable R1-10: this Mac's own cleanup, fetched back, is confirmed and leaves the queue.
                XCTAssertEqual(try receive(library, macs, arrival(next)), [.confirmed], label)
            }
            XCTAssertEqual(cleanups.map(\.itemID), [first.version.itemID, second.version.itemID], label)
            XCTAssertEqual(cleanups.map(\.resolves), [firstResolution.resolves, secondResolution.resolves], label)
            try assertFresh(cleanups[1], over: [second.version.vector, secondResolution.vector], macs)
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [], label)
            XCTAssertEqual(try library.vault.syncConflicts(), [], label)
        }
    }

    /// Astra R2-1: deciding one branch keeps another open branch's recycle in the row.
    func testDecidingOneBranchKeepsAnotherBranchsRecycle() async throws {
        let (library, macs) = try await makeMember()
        let (remote, first, id) = try arrivedBranch(library, macs, "SYNTHETIC-KEEPS-RECYCLE")
        let deleting = try macs.item("B", Macs.id("deleting branch"), ["B": 2], kind: .branch, origin: remote.version.itemID,
                                     content: nil)
        XCTAssertEqual(try receive(library, macs, deleting), [.conflict])
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id])
        try resolve(library, try conflict(library, source: first.version.itemID.rawValue), .keepThisMacs)
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id], "the deleting branch is still open")
        XCTAssertNotNil(try clockRow(library, id), "and its recycle clock")
    }

    // MARK: Positive confirmation before a cleanup (Astra R1-4, R2-2)

    /// A resolution a conflict turned into this Mac's branch keeps its plan, and the cleanup waits until a version
    /// of the original that covers both decided sides applies.
    func testACleanupWaitsForAVersionCoveringItsResolution() async throws {
        let (library, macs) = try await makeMember()
        let (remote, branch, _) = try arrivedBranch(library, macs, "SYNTHETIC-COVERED")
        let item = remote.version.itemID
        try resolve(library, try conflict(library), .keepThisMacs)
        let newer = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-COVERED", value: "synthetic-newer"))
        XCTAssertEqual(try receive(library, macs, newer), [.conflict])
        let own = try send(library, macs)
        XCTAssertEqual(own.map(\.kind), [.branch], "the resolution became this Mac's branch, and no cleanup")
        XCTAssertEqual(try build(library, macs), [], "nothing covers the resolution yet")

        let mine = try XCTUnwrap(own.first)
        let decided = try macs.item("B", item, ["A": 1, "B": 3, "Here": mine.vector.counter(for: try here(macs))],
                                    resolves: [newer.version.digest, mine.digest],
                                    content: Macs.credential("SYNTHETIC-COVERED", value: "synthetic-value"))
        XCTAssertEqual(try receive(library, macs, decided), [.applied])
        let cleanup = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(cleanup.itemID, branch.version.itemID)
        XCTAssertEqual(cleanup.resolves, [remote.version.digest, branch.version.digest].sorted())
        try assertFresh(cleanup, over: [branch.version.vector, decided.version.vector], macs)
    }

    /// Keep Both's order holds even when a permission-only conflict would resolve the original automatically.
    func testKeepBothsOrderHoldsBeforeAnAutomaticResolution() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _, _) = try arrivedBranch(library, macs, "SYNTHETIC-ORDERED")
        try resolve(library, try conflict(library), .keepBoth)
        let stricter = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-ORDERED", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, stricter), [.conflict])
        let first = try send(library, macs)
        XCTAssertEqual(first.count, 1)
        XCTAssertNotEqual(first.first?.itemID, remote.version.itemID, "the new item first")
        let automatic = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(automatic.itemID, remote.version.itemID)
        XCTAssertEqual(try object(automatic.content).permission, .hidden)
        XCTAssertEqual(automatic.vector.compare(stricter.version.vector), .dominates)
    }

    // MARK: Delayed confirmations (Astra R1-6)

    /// A Hide built on the original, a choice before its confirmation, then the confirmation: the resolution keeps
    /// the pointwise maximum it was chosen on and dominates both tips.
    func testAChoiceBeforeAHidesConfirmationKeepsItsMergedBase() async throws {
        let (library, macs) = try await makeMember()
        let (_, branch, id) = try arrivedBranch(library, macs, "SYNTHETIC-DELAYED")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs).first)
        try resolve(library, try conflict(library), .keepThisMacs)
        try confirm(library, [restriction])
        let resolution = try XCTUnwrap(try build(library, macs).first)
        try assertFresh(resolution, over: [restriction.vector, branch.version.vector], macs)
        XCTAssertEqual(resolution.resolves, [restriction.digest, branch.version.digest].sorted())
    }

    // MARK: Restore and the Recycle Bin (Astra R1-3, Fable R1-5; Astra R1-2, Fable R1-9)

    /// A restore before Accept the Deletion is confirmed moves to a new item, and the deletion stays; no restriction
    /// is built over the superseded original meanwhile (Fable R1-3).
    func testARestoreBeforeAcceptedDeletionIsConfirmedMovesToANewItem() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-RESTORE")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-RESTORE", value: "synthetic-local"),
                                                   using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: nil)),
                       [.conflict])
        try send(library, macs)
        try resolve(library, try conflict(library), .acceptTheDeletion)
        XCTAssertEqual(try build(library, macs, frozen: true), [], "no restriction over the superseded original")
        try library.vault.restoreRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try library.vault.listTextCredentials().map(\.id), [id])
        XCTAssertNil(try record(library, remote.version.itemID)?.credentialID)
        let built = try build(library, macs)
        XCTAssertEqual(built.first { $0.itemID == remote.version.itemID }?.meaning, .deletingResolution)
        let created = try XCTUnwrap(built.first { $0.itemID != remote.version.itemID })
        XCTAssertEqual(try object(created.content).components.first?.value, .text("synthetic-local"))
        XCTAssertNil(try object(created.content).deletedAt)
    }

    /// Discarding a collision gives the kept credential back its own recycle state and expiry, so a purge never
    /// takes it.
    func testCollisionDiscardRestoresTheKeptCredentialsLimits() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-KEPT")
        try library.create("SYNTHETIC-TAKEN", .ask)
        let renamed = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN", value: "synthetic-renamed", expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
            deletedAt: Date(timeIntervalSince1970: 1_800_000_200)))
        XCTAssertEqual(try receive(library, macs, renamed), [.collision])
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id], "the arrival's recycle")
        try library.vault.resolveSyncCollision(itemID: remote.version.itemID, digest: renamed.version.digest,
                                               choice: .discard, renameSuffix: { "(from B \($0))" }, using: .allow)
        XCTAssertEqual(try library.vault.listRecycledTextCredentials(), [])
        XCTAssertNil(try stored(library, id).expiresAt)
        XCTAssertNil(try clockRow(library, id))
        XCTAssertEqual(try library.store.purgeRecycledCredentials(
            deletedOnOrBefore: sharedDateFormatter.string(from: Date(timeIntervalSince1970: 4_000_000_000)), afterFetch: true), [])
    }

    // MARK: Names, freezes and stale choices (Astra R1-11, Fable R1-8, Astra R1-7)

    /// On a Mac that applied the deletion, Keep the Edit takes a free name: the original's recycled copy holds its
    /// own, and stays.
    func testKeepTheEditOnAMacHoldingTheDeletedCopyTakesAFreeName() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-THIRD")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", remote.version.itemID, ["A": 1, "B": 1], content: nil)),
                       [.applied])
        let edit = try macs.item("B", Macs.id("edit branch"), ["B": 2], kind: .branch, origin: remote.version.itemID,
                                 content: Macs.credential("SYNTHETIC-THIRD", value: "synthetic-edit"))
        XCTAssertEqual(try receive(library, macs, edit), [.conflict])
        let shown = try conflict(library)
        XCTAssertEqual(shown.kind, .deletedHere)
        try resolve(library, shown, .keepTheEdit)
        let copy = try XCTUnwrap(try library.vault.listTextCredentials().first)
        XCTAssertEqual(copy.name, "SYNTHETIC-THIRD (from B)")
        XCTAssertEqual(try value(library, copy.id), "synthetic-edit")
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id], "the deleted copy stays")
    }

    /// A row a choice creates while frozen takes the freeze.
    func testARowAChoiceCreatesWhileFrozenTakesTheFreeze() async throws {
        let (library, macs) = try await makeMember()
        _ = try arrivedBranch(library, macs, "SYNTHETIC-FROZEN-COPY")
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try resolve(library, try conflict(library), .keepBoth)
        let copy = try XCTUnwrap(try library.vault.listTextCredentials().first { $0.name == "SYNTHETIC-FROZEN-COPY (from B)" })
        XCTAssertTrue(try library.state(copy.id).contains(.freeze))
    }

    /// So does one whose name collided.
    func testACollisionResolvedWhileFrozenTakesTheFreeze() async throws {
        let (library, macs) = try await makeMember()
        _ = try library.create("SYNTHETIC-TAKEN", .ask)
        let loser = try macs.item("A", Macs.id("frozen loser"), ["A": 1], content: Macs.credential("SYNTHETIC-TAKEN", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, loser), [.collision])
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.vault.resolveSyncCollision(itemID: loser.version.itemID, digest: loser.version.digest, choice: .rename("SYNTHETIC-RENAMED"),
                                               renameSuffix: { "\($0)" }, using: .allow)
        let id = try credentialID(library, loser.version.itemID)
        XCTAssertTrue(try library.state(id).contains(.freeze))
        XCTAssertEqual(try library.row(id), .ask)
    }

    /// A choice made on what was shown is refused once a side or this Mac's unsent change has changed.
    func testAStaleChoiceIsRefused() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _, id) = try arrivedBranch(library, macs, "SYNTHETIC-STALE")
        let shown = try conflict(library)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-STALE", value: "synthetic-newer"))), [.applied])
        XCTAssertThrowsError(try resolve(library, shown, .keepTheOthers)) {
            XCTAssertEqual($0 as? SyncResolutionError, .changed)
        }
        XCTAssertEqual(try value(library, id), "synthetic-newer")
        let fresh = try conflict(library)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertThrowsError(try resolve(library, fresh, .keepTheOthers)) {
            XCTAssertEqual($0 as? SyncResolutionError, .changed)
        }
        try resolve(library, try conflict(library), .keepTheOthers)
        XCTAssertEqual(try value(library, id), "synthetic-a")
    }
}
