import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// State a settled conflict leaves behind: the marker and the queue after two Macs clean up one branch, this Mac's
/// closed branch after an automatic resolution, and a restriction that applied alone while a freeze held its version.
/// From the reviews of #466 and #467. Synthetic values only.
extension SyncConflictTests {
    // MARK: Two cleanups of one branch

    /// #467 Fable R1-2: A cleans up a branch B's cleanup already closed. The resolution applied, so nothing is waited
    /// for, and a Hide is fulfilled once its version is confirmed.
    func testASecondCleanupOfACleanedBranchWaitsForNothing() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-CLEANED-TWICE")
        let item = remote.version.itemID
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-resolved")
        XCTAssertEqual(try receive(library, macs, resolution), [.applied])
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
        let second = try macs.item("A", branch.itemID, ["A": 1, "B": 3, "Here": branch.vector.counter(for: try here(macs))],
                                   kind: .branch, origin: item, resolves: cleanup.version.resolves, content: nil)
        XCTAssertEqual(second.version.vector.compare(cleanup.version.vector), .concurrent)
        XCTAssertEqual(try receive(library, macs, second), [.closedBranch])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution, "the first cleanup's resolution applied")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try send(library, macs)
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled once confirmed")
    }

    /// #467 Astra R2-1: this Mac's cleanup is built when another Mac's cleanup of the same branch arrives. CloudKit
    /// holds that one, so this Mac's is never saved: it leaves the queue, and the branch stays closed.
    func testThisMacsLosingCleanupLeavesTheQueue() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-LOSING-CLEANUP")
        try resolve(library, try conflict(library), .keepThisMacs)
        let resolution = try XCTUnwrap(try send(library, macs).first)
        let mine = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(mine.meaning, .cleanup)
        let theirs = try macs.item("B", branch.itemID, ["B": 3, "Here": resolution.vector.counter(for: try here(macs))],
                                   kind: .branch, origin: remote.version.itemID, resolves: resolution.resolves, content: nil)
        XCTAssertEqual(theirs.version.vector.compare(mine.vector), .concurrent)
        XCTAssertEqual(try receive(library, macs, theirs), [.closedBranch])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [], "it lost to B's")
        XCTAssertEqual(try build(library, macs), [], "and is not built again")
        let closed = try record(library, branch.itemID)
        XCTAssertEqual(closed?.payload.closed, true)
        XCTAssertEqual(try closed?.payload.applied?.version().digest, theirs.version.digest)
        XCTAssertNil(try record(library, remote.version.itemID)?.payload.awaitedResolution)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.state(id).reasons, [])
    }

    // MARK: A closed own branch

    /// #466 Astra R2-1: B's resolution closes this Mac's branch while a Hide is pending on it, and differs from that
    /// pending side in the permission alone. The automatic resolution consumes the pending side, so the closed branch
    /// stands for nothing any more, and the next change builds on the resolution.
    func testAnAutomaticResolutionReleasesTheClosedOwnBranch() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-CLOSED-OWN")
        let item = remote.version.itemID
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let (resolution, _) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-local")
        XCTAssertEqual(try receive(library, macs, resolution), [.conflict], "against the pending Hide")
        XCTAssertEqual(try record(library, branch.itemID)?.payload.closed, true)
        XCTAssertEqual(try record(library, item)?.payload.ownBranch, branch.itemID.rawValue, "the pending Hide builds on it")
        let automatic = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(automatic.itemID, item)
        XCTAssertEqual(try object(automatic.content).permission, .hidden)
        XCTAssertNil(try record(library, item)?.payload.ownBranch, "nothing builds on it any more")
        try confirm(library, [automatic])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-CLOSED-OWN", value: "synthetic-next",
                                                                 permission: .hidden), using: .allow)
        XCTAssertEqual(try intent(library, credential: id).base?.digest, automatic.digest.rawValue)
        try assertFresh(try XCTUnwrap(try build(library, macs).first), over: [automatic.vector], macs)
    }

    // MARK: A restriction that applied alone

    /// #467 Astra R1-1 = Fable R1-3: B's Hidden successor restricted this credential while a freeze held it, and a
    /// change made here meanwhile meets it after the thaw. The automatic resolution, or Keep This Mac's, takes it in,
    /// so its confirmation ends the restriction: a Hide chosen again is fulfilled, and B's later unhide stays.
    func testAConfirmedResolutionOfAFrozenSuccessorEndsItsRestriction() async throws {
        for isAutomatic in [true, false] {
            let label = "automatic: \(isAutomatic)"
            let (library, macs) = try await makeMember()
            let name = "SYNTHETIC-RESTRICTED-ALONE"
            let (remote, id) = try remoteCredential(library, macs, name)
            let item = remote.version.itemID
            let successor = try macs.item("B", item, ["B": 2], content: Macs.credential(
                name, value: isAutomatic ? "synthetic-value" : "synthetic-b", permission: .hidden))
            XCTAssertEqual(try receive(library, macs, successor, frozen: true), [.restricted], label)
            XCTAssertEqual(try library.state(id).restricted, .hidden, label)
            if isAutomatic {
                try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
                try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
            } else {
                _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-local",
                                                                         permission: .hidden), using: .allow)
            }
            XCTAssertEqual(try receive(library, macs, successor), [.conflict], label)
            if !isAutomatic {
                try send(library, macs)
                try resolve(library, try conflict(library), .keepThisMacs)
            }
            let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, label)
            XCTAssertEqual(resolution.vector.compare(successor.version.vector), .dominates, label)
            XCTAssertEqual(try object(resolution.content).permission, .hidden, label)
            XCTAssertEqual(try library.state(id).restricted, .hidden, "\(label): not confirmed yet")
            try confirm(library, [resolution])
            XCTAssertNil(try library.state(id).restricted, "\(label): the confirmed resolution decided it")
            XCTAssertEqual(try library.row(id), .hidden, label)

            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            XCTAssertFalse(try library.state(id).hasHideIntent, "\(label): Hidden is current")
            let unhide = try macs.item("B", item, ["B": 3, "Here": resolution.vector.counter(for: try here(macs))],
                                       content: Macs.credential(name, value: "synthetic-later"))
            XCTAssertEqual(try receive(library, macs, unhide), [.applied], label)
            XCTAssertEqual(try library.row(id), .ask, "\(label): B's later unhide")
        }
    }

    /// A version confirmed here ends nothing it does not dominate: not a restriction-only version built during the
    /// freeze, nor a resolution of one of two successors whose restrictions applied alone.
    func testAConfirmationThatMissesAFrozenSuccessorKeepsItsRestriction() async throws {
        let (library, macs) = try await makeMember()
        let name = "SYNTHETIC-STILL-RESTRICTED"
        let (remote, id) = try remoteCredential(library, macs, name, permission: .allowed)
        let item = remote.version.itemID
        let first = try macs.item("B", item, ["B": 2], content: Macs.credential(name, permission: .hidden))
        let second = try macs.item("A", item, ["A": 1, "B": 1], content: Macs.credential(name, value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, second, first, frozen: true), [.restricted, .restricted])
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs, frozen: true).first, "Ask, built while frozen")
        try confirm(library, [restriction])
        XCTAssertEqual(try library.state(id).restricted, .hidden, "it knows neither successor")

        try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try receive(library, macs, first), [.conflict])
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(resolution.vector.compare(first.version.vector), .dominates)
        XCTAssertEqual(resolution.vector.compare(second.version.vector), .concurrent)
        try confirm(library, [resolution])
        XCTAssertEqual(try library.state(id).restricted, .hidden, "A's successor still waits")
    }

    /// The frozen successor then applies in full and its writer is removed. Discard with no version to return to restricts
    /// the row again, for its own reason: what the earlier restriction waited for no longer ends it.
    func testADiscardsRestrictionDoesNotTakeAnEarlierOnesEnd() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-RESTRICTED-THEN-DISCARDED", permission: .allowed)
        let item = remote.version.itemID
        let successor = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-RESTRICTED-THEN-DISCARDED",
                                                                                   permission: .hidden))
        XCTAssertEqual(try receive(library, macs, successor, frozen: true), [.restricted])
        XCTAssertEqual(try record(library, item)?.payload.restrictedBy, SyncVersionReference(successor.version))
        XCTAssertEqual(try receive(library, macs, successor), [.applied])
        XCTAssertNil(try library.state(id).restricted)
        try await macs.remove("B", by: "A")
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here"))
        try library.vault.decideSyncHolds([try XCTUnwrap(try library.vault.syncHolds().first)], choice: .discard,
                                          renameSuffix: { _, number in "(from B \(number))" }, using: .allow)
        XCTAssertEqual(try library.state(id).restricted, .ask)
        XCTAssertNil(try record(library, item)?.payload.restrictedBy)
    }
}
