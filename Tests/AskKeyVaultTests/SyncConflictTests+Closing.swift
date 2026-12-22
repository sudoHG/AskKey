import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Closing branches on arrival, a collision's reason on a row created later, and one group identity on a member
/// (the items #455, #457 and #459 handed over). Synthetic values only.
extension SyncConflictTests {
    /// Astra R1-4: a resolution that meets a newer edit of the original as a conflict still closes the branch it
    /// names.
    func testAResolutionMeetingANewerOriginalEditStillClosesItsBranch() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("origin"), branchID = Macs.id("branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-RACE", permission: .allowed))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-RACE", value: "synthetic-c", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, original, branch), [.applied, .conflict])
        let id = try credentialID(library, item)
        let newer = try macs.item("A", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-RACE", value: "synthetic-newer", permission: .allowed))
        XCTAssertEqual(try apply(library, macs, newer), [.applied])
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: branchID.rawValue, cap: .hidden)])

        let resolution = try macs.item("B", item, ["B": 2, "C": 1], resolves: [original.version.digest, branch.version.digest],
                                       content: Macs.credential("SYNTHETIC-RACE", value: "synthetic-resolved", permission: .ask))
        XCTAssertEqual(try apply(library, macs, resolution), [.conflict])
        XCTAssertEqual(try record(library, branchID)?.payload.closed, true)
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: resolution.version.digest.rawValue, cap: .ask)],
                       "only the resolution's own conflict stays")
        XCTAssertEqual(try apply(library, macs, branch), [.ignored])
    }

    /// Fable R1-6: a later version of a branch, or a cleanup, naming another origin is set aside.
    func testABranchVersionOrCleanupNamingAnotherOriginIsSetAside() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("origin"), other = Macs.id("other origin"), branchID = Macs.id("branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-ORIGIN"))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-c"))
        try apply(library, macs, original, try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-OTHER")),
                  branch)
        let moved = try macs.item("C", branchID, ["C": 2], kind: .branch, origin: other,
                                  content: Macs.credential("SYNTHETIC-OTHER", value: "synthetic-moved"))
        let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: other,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try apply(library, macs, moved, cleanup), [.setAside, .setAside])
        XCTAssertNotEqual(try record(library, branchID)?.payload.closed, true)
        XCTAssertEqual(try library.state(try credentialID(library, item)).reasons.count, 1)
        XCTAssertEqual(try library.state(try credentialID(library, other)).reasons, [])
    }

    /// Astra R1-3, corrected by #467's verification (Fable R1-1, R1-2). A cleanup is built only after its resolution
    /// is confirmed, so one that closes the last decision before the resolution has applied here leaves the Hide
    /// intent for that resolution, a Hide chosen again meanwhile included. An Allow resolution then gets Hidden
    /// published over it, and a Hidden one fulfils the intent at its apply. Either arrival order ends the same. The
    /// cleanup and the resolution are B's, with the vectors B builds them on.
    func testACleanupBeforeItsResolutionLeavesTheHideIntentForTheResolution() async throws {
        let cases: [(cleanupFirst: Bool, resolved: CredentialPermission)] = [(true, .allowed), (false, .allowed),
                                                                             (true, .hidden), (false, .hidden)]
        for (index, test) in cases.enumerated() {
            let (library, macs, id, item, versions) = try await hiddenBranch("SYNTHETIC-HIDDEN-CLEANUP-\(index)",
                                                                             resolved: test.resolved)
            let order = test.cleanupFirst ? [versions.cleanup, versions.resolution] : [versions.resolution, versions.cleanup]
            XCTAssertEqual(try receive(library, macs, order[0]), test.cleanupFirst ? [.closedBranch] : [.applied])
            if test.cleanupFirst {
                XCTAssertTrue(try library.state(id).hasHideIntent, "case \(index): left for the resolution")
                try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
                XCTAssertTrue(try library.state(id).hasHideIntent, "case \(index): a Hide chosen again waits too")
            }
            XCTAssertEqual(try receive(library, macs, order[1]), test.cleanupFirst ? [.applied] : [.closedBranch])
            XCTAssertEqual(try library.row(id), .hidden, "case \(index)")
            XCTAssertEqual(try library.vault.syncConflicts(), [], "case \(index)")
            if test.resolved == .hidden {
                XCTAssertFalse(try library.state(id).hasHideIntent, "case \(index): fulfilled at the resolution's apply")
                XCTAssertEqual(try build(library, macs), [], "case \(index)")
            } else {
                XCTAssertTrue(try library.state(id).hasHideIntent, "case \(index)")
                let hidden = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "case \(index)")
                XCTAssertEqual(try object(hidden.content).permission, .hidden, "case \(index): Hidden published over it")
                try assertFresh(hidden, over: [versions.resolution.version.vector], macs)
                try confirm(library, [hidden])
                XCTAssertFalse(try library.state(id).hasHideIntent, "case \(index): fulfilled once confirmed")
            }
        }
    }

    /// #467 Fable R1-1: a successor of the resolution, Hidden, applied before the cleanup arrives. The branch is still
    /// open then, so its apply fulfils nothing; the cleanup closes the last decision over an applied version that
    /// dominates the branch, and fulfils the intent.
    func testACleanupAfterASuccessorOfItsResolutionFulfilsTheHideIntent() async throws {
        let (library, macs, id, item, versions) = try await hiddenBranch("SYNTHETIC-HIDDEN-SUCCESSOR", resolved: .allowed)
        let successor = try macs.item("B", item, ["A": 1, "B": 4, "Here": versions.here], content: Macs.credential(
            "SYNTHETIC-HIDDEN-SUCCESSOR", value: "synthetic-a", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, successor), [.applied])
        XCTAssertTrue(try library.state(id).hasHideIntent, "the branch is still open")
        XCTAssertEqual(try receive(library, macs, versions.cleanup), [.closedBranch])
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled at the cleanup")
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden))
    }

    /// #467 Fable R1-1, with Astra R1-5: a successor of the resolution, written by A, concurrent with the cleanup and
    /// carrying Hidden, applies after the cleanup. It dominates the branch the cleanup closed, so it decides what the
    /// cleanup left to the resolution and fulfils the intent; the resolution then is a stale replay.
    func testASuccessorOfTheResolutionAfterItsCleanupFulfilsTheHideIntent() async throws {
        let (library, macs, id, item, versions) = try await hiddenBranch("SYNTHETIC-HIDDEN-LATER", resolved: .allowed)
        XCTAssertEqual(try receive(library, macs, versions.cleanup), [.closedBranch])
        XCTAssertNotNil(try record(library, item)?.payload.awaitedResolution, "the resolution has not applied")
        let successor = try macs.item("A", item, ["A": 2, "B": 2, "Here": versions.here], content: Macs.credential(
            "SYNTHETIC-HIDDEN-LATER", value: "synthetic-a", permission: .hidden))
        XCTAssertEqual(try receive(library, macs, successor), [.applied])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled at the successor's apply")
        XCTAssertEqual(try receive(library, macs, versions.resolution), [.ignored])
    }

    /// #467 Fable R1-2: an edit confirmed after the cleanup does not dominate the branch the cleanup closed, so it is
    /// not what decides it, and the Hide intent still waits for the resolution. The resolution then meets the edit as a
    /// conflict; the choice between them takes both in, carries Hidden and ends the wait.
    func testAnEditConfirmedAfterTheCleanupLeavesTheHideIntentForTheResolution() async throws {
        let (library, macs, id, item, versions) = try await hiddenBranch("SYNTHETIC-HIDDEN-EDIT", resolved: .allowed)
        XCTAssertEqual(try receive(library, macs, versions.cleanup), [.closedBranch])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-HIDDEN-EDIT", value: "synthetic-edit",
                                                                 permission: .hidden), using: .allow)
        let edit = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(edit.content).permission, .hidden)
        XCTAssertTrue(try library.state(id).hasHideIntent, "the resolution has not applied")
        XCTAssertNotNil(try record(library, item)?.payload.awaitedResolution)

        XCTAssertEqual(try receive(library, macs, versions.resolution), [.conflict])
        XCTAssertTrue(try library.state(id).hasHideIntent)
        XCTAssertEqual(try library.row(id), .hidden)
        try resolve(library, try conflict(library), .keepTheOthers)
        XCTAssertEqual(try value(library, id), "synthetic-a")
        let decided = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(decided.content).permission, .hidden, "over the resolution's Allow")
        try assertFresh(decided, over: [edit.vector, versions.resolution.version.vector], macs)
        XCTAssertNotNil(try record(library, item)?.payload.awaitedResolution, "until it is confirmed")
        try confirm(library, [decided])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
        XCTAssertFalse(try library.state(id).hasHideIntent)
        XCTAssertEqual(try library.row(id), .hidden)
    }

    /// B's credential, A's Allow branch of it, and a Hide here confirmed as a restriction-only version while the branch
    /// is open. On B, which applied that version, Keep the Other's publishes a resolution carrying `resolved`: the
    /// branch's Allow, or Hidden while B has a Hide intent of its own. Then the branch's cleanup.
    private func hiddenBranch(_ name: String, resolved: CredentialPermission) async throws
        -> (SyncPermissionLibrary, Macs, String, SyncID,
            (resolution: SyncInboundItem, cleanup: SyncInboundItem, here: UInt64)) {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, name)
        let item = remote.version.itemID
        let branch = try macs.item("A", Macs.id("\(name) branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential(name, value: "synthetic-a", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try send(library, macs).first, "on the original, this Mac's side")
        XCTAssertEqual(restriction.itemID, item)
        XCTAssertTrue(try library.state(id).hasHideIntent, "not while the branch is open")
        let here = restriction.vector.counter(for: try self.here(macs))
        let resolves = [restriction.digest, branch.version.digest]
        let resolution = try macs.item("B", item, ["A": 1, "B": 2, "Here": here], resolves: resolves,
                                       content: Macs.credential(name, value: "synthetic-a", permission: resolved))
        let cleanup = try macs.item("B", branch.version.itemID, ["A": 1, "B": 3, "Here": here], kind: .branch,
                                    origin: item, resolves: resolves, content: nil)
        return (library, macs, id, item, (resolution, cleanup, here))
    }

    /// Fable R2-1: a credential created while a concurrent collision of its item is open takes that collision's
    /// reason, and the retry, which finds the name taken by that credential's own item, converges as a conflict
    /// the person resolves.
    func testACredentialCreatedWhileItsItemsCollisionIsOpenTakesItsReasonAndTheRetryConverges() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-TAKEN", .ask)
        let item = Macs.id("arriving")
        let held = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-TAKEN", value: "synthetic-a",
                                                                                permission: .hidden))
        XCTAssertEqual(try receive(library, macs, held), [.collision])
        let concurrent = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-FREE", value: "synthetic-b",
                                                                                      permission: .allowed))
        XCTAssertEqual(try receive(library, macs, concurrent), [.applied])
        let id = try credentialID(library, item)
        XCTAssertEqual(try library.state(id).reasons, [.collision(source: held.version.digest.rawValue, cap: .hidden)])
        XCTAssertEqual(try library.row(id), .hidden)

        XCTAssertEqual(try library.vault.retrySyncCollisions(context: macs.context(here: "Here")), [.conflict])
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: held.version.digest.rawValue, cap: .hidden)])
        let shown = try conflict(library)
        XCTAssertTrue(shown.isReady, "both sides are signed")
        try resolve(library, shown, .keepThisMacs)
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(Set(resolution.resolves), [held.version.digest, concurrent.version.digest])
        XCTAssertEqual(try object(resolution.content).name, "SYNTHETIC-FREE")
        XCTAssertEqual(try library.vault.syncCollisions(), [])
    }

    /// Astra R1-6: a member deletes a group in every spelling that normalizes alike and ungroups every credential
    /// in any of them; a Mac in no library still matches exactly.
    func testAMemberDeletesAGroupInEverySpellingThatNormalizesAlike() async throws {
        let (member, _) = try await makeMember()
        let solo = try makeLibrary()
        for library in [member, solo] {
            try library.vault.createCredentialGroup("Synthetic-Ops", using: .allow)
            _ = try library.vault.createTextCredential(.init(name: "SYNTHETIC-GROUPED", value: "synthetic-value",
                                                             groupName: "SYNTHETIC-OPS"), using: .allow)
            try library.vault.deleteCredentialGroup("synthetic-ops", using: .allow)
        }
        XCTAssertEqual(try member.vault.listCredentialGroups(), [])
        XCTAssertNil(try member.vault.listTextCredentials().first?.groupName)
        XCTAssertEqual(try solo.vault.listCredentialGroups(), ["SYNTHETIC-OPS", "Synthetic-Ops"], "unchanged")
    }
}
