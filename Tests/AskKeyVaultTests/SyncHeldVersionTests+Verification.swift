import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the verification review of #464 (Astra R1, R2 on `cb131b4`): local changes across decisions,
/// one content source, covering arrivals, departures of stored conflict sides and branches, and serialized
/// held-branch resolutions.
extension SyncHeldVersionTests {
    /// R1-1 (P0): an offline edit made on the version later withdrawn survives Keep, as the branch, across restarts.
    func testKeepKeepsAnOfflineEditMadeOnTheWithdrawnVersionAcrossRestarts() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("offline edit")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-OFFLINE", value: "synthetic-a"))
        let withdrawn = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-OFFLINE",
                                                                                            value: "synthetic-w"))
        XCTAssertEqual(try receive(library, macs, first, withdrawn), [.applied, .applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OFFLINE", value: "synthetic-here"),
                                                   using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try restart(library)
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.choices, [.keep, .discard])
        try decide(library, hold, .keep)
        try restart(library)
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 2, "the kept version and the edit's branch")
        let kept = try XCTUnwrap(built.first { $0.itemID == item })
        let branch = try XCTUnwrap(built.first { $0.kind == .branch })
        XCTAssertEqual(try object(kept.content).components.first?.value, .text("synthetic-w"))
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-here"), "the edit is kept")
        XCTAssertEqual(branch.originID, item)
        XCTAssertEqual(try library.vault.syncConflicts().map(\.source), [branch.itemID.rawValue], "shown as a conflict")
    }

    /// R1-2: Discard restores and publishes one content, the fallback's, with the waiting Hide on it, here and on a
    /// second Mac after confirmation.
    func testDiscardPublishesTheContentItRestores() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("one source")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-SOURCE", value: "synthetic-a"))
        let withdrawn = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-SOURCE",
                                                                                            value: "synthetic-w"))
        XCTAssertEqual(try receive(library, macs, first, withdrawn), [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs, frozen: true).first)
        XCTAssertEqual(try object(restriction.content).components.first?.value, .text("synthetic-w"))
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .discard)
        XCTAssertEqual(try value(library, id), "synthetic-a")
        let covering = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        XCTAssertEqual(try object(covering.content).components.first?.value, .text("synthetic-a"))
        XCTAssertEqual(try object(covering.content).permission, .hidden)
        try confirm(library, [covering])
        let other = try secondMac(library)
        XCTAssertEqual(try receive(on: other, macs, first, withdrawn, arrival(covering)), [.applied, .held, .applied])
        XCTAssertEqual(try value(other, try credentialID(other, item)), "synthetic-a")
    }

    /// R1-3: a covering version over this Mac's unsent recycle keeps it recycled, its time and clock as they were;
    /// over an unsent permission change, the version's recycle stays and the change's permission too.
    func testACoveringVersionKeepsThisMacsUnsentRecycleAndPermission() async throws {
        let (library, macs) = try await makeMember()
        let binned = Macs.id("pending recycle"), toggled = Macs.id("pending toggle")
        let binnedFirst = try macs.item("A", binned, ["A": 3], content: Macs.credential("SYNTHETIC-BIN"))
        let binnedB = try macs.item("B", binned, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-BIN", value: "b"))
        let toggledFirst = try macs.item("A", toggled, ["A": 3], content: Macs.credential("SYNTHETIC-TOG", permission: .allowed))
        let toggledB = try macs.item("B", toggled, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-TOG", value: "b",
                                                                                               permission: .allowed))
        XCTAssertEqual(try receive(library, macs, binnedFirst, binnedB, toggledFirst, toggledB),
                       [.applied, .applied, .applied, .applied])
        let binnedID = try credentialID(library, binned), toggledID = try credentialID(library, toggled)
        try library.vault.deleteTextCredential(id: binnedID, using: .allow)
        let recycledAt = try XCTUnwrap(try stored(library, binnedID).deletedAt)
        let clock = { try library.store.readSyncTables { try $0.recycleClock(credentialID: binnedID) } }
        let recycleClock = try clock()
        try library.vault.updateCredentialPermission(id: toggledID, permission: .ask, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let removedAt = Date(timeIntervalSince1970: 1_800_000_900)
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", binned, ["A": 5, "B": 2], content: Macs.credential("SYNTHETIC-BIN",
                                                                                                         value: "c")),
                                   try macs.item("A", toggled, ["A": 5, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-TOG", value: "c", permission: .allowed, deletedAt: removedAt))),
                       [.applied, .applied])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try stored(library, binnedID).deletedAt, recycledAt, "the unsent recycle stays, with its time")
        XCTAssertEqual(try clock(), recycleClock, "and its clock (Fable R1-7)")
        XCTAssertNotNil(try stored(library, toggledID).deletedAt, "the version's recycle stays")
        XCTAssertEqual(try library.row(toggledID), .ask)
        let built = try build(library, macs)
        XCTAssertNotNil(try object(built.first { $0.itemID == binned }?.content).deletedAt)
        let toggledOut = try object(built.first { $0.itemID == toggled }?.content)
        XCTAssertEqual(toggledOut.permission, .ask)
        XCTAssertNotNil(toggledOut.deletedAt)
    }

    /// R1-4: resolving the conflict this Mac's own branch carries keeps a Discard's covering counters.
    func testResolvingThisMacsOwnBranchKeepsADiscardsCoveringCounters() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("own branch covering")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-OWN-BRANCH", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-OWN-BRANCH", value: "synthetic-here"), using: .allow)
        let other = try macs.item("A", item, ["A": 4], content: Macs.credential("SYNTHETIC-OWN-BRANCH", value: "synthetic-x"))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        let ownBranch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential("SYNTHETIC-OWN-BRANCH", value: "b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .discard)
        try resolve(library, try conflict(library), .keepThisMacs)
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == item })
        try assertFresh(resolution, over: [held.version.vector, ownBranch.vector, other.version.vector], macs)
    }

    /// R1-5: the removed Mac's conflict side leaves the conflict for a hold, as its version arriving after the
    /// departure is held; R1-8: a covering conflict side accepted before the departure covers the withdrawn version.
    func testADepartureMovesStoredConflictSidesAndKeepsWhatTheyCover() async throws {
        let (library, macs) = try await makeMember()
        let before = Macs.id("side before"), after = Macs.id("side after"), covered = Macs.id("covered side")
        let names = [(before, "SYNTHETIC-BEFORE"), (after, "SYNTHETIC-AFTER"), (covered, "SYNTHETIC-COVERED-SIDE")]
        for (item, name) in names {
            let content = try Macs.credential(name)
            let first = item == covered ? try macs.item("B", item, ["A": 3, "B": 2], content: content)
                : try macs.item("A", item, ["A": 3], content: content)
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                       .init(name: name, value: "synthetic-here"), using: .allow)
        }
        let sideBefore = try macs.item("B", before, ["A": 3, "B": 4], content: Macs.credential("SYNTHETIC-BEFORE", value: "b"))
        let coveringSide = try macs.item("A", covered, ["A": 5, "B": 2], content: Macs.credential("SYNTHETIC-COVERED-SIDE",
                                                                                                  value: "a"))
        XCTAssertEqual(try receive(library, macs, sideBefore, coveringSide), [.conflict, .conflict])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let sideAfter = try macs.item("B", after, ["A": 3, "B": 4], content: Macs.credential("SYNTHETIC-AFTER", value: "b"))
        XCTAssertEqual(try receive(library, macs, sideAfter), [.held])

        let holds = try library.vault.syncHolds()
        XCTAssertEqual(Set(holds.map(\.itemID)), [before, after], "either order ends with a hold")
        XCTAssertEqual(try library.vault.syncConflicts().map(\.itemID), [covered], "only the eligible conflict stays")
        let beforeID = try credentialID(library, before), coveredID = try credentialID(library, covered)
        XCTAssertFalse(try library.state(beforeID).reasons.contains { $0.kind == .conflict })
        XCTAssertEqual(try library.row(coveredID), .ask, "covered at the departure: not withdrawn")
        XCTAssertTrue(try build(library, macs).contains { $0.kind == .branch && $0.originID == covered })
    }

    /// R1-5: a group's conflict side from the removed Mac leaves the conflict for a hold, whose automatic Discard
    /// then builds.
    func testADepartureMovesAGroupsConflictSideToAHold() async throws {
        let (library, macs) = try await makeMember()
        let team = Macs.id("conflicted group")
        let first = try group(macs, "A", team, ["A": 3], "SYNTHETIC-TEAM-SIDE")
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        try library.vault.deleteCredentialGroup("SYNTHETIC-TEAM-SIDE", using: .allow)
        let side = try group(macs, "B", team, ["A": 3, "B": 2], "SYNTHETIC-TEAM-RENAMED")
        XCTAssertEqual(try receive(library, macs, side), [.conflict])
        XCTAssertTrue(try library.vault.listCredentialGroups().contains("SYNTHETIC-TEAM-RENAMED"))
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try withdraw(library, macs), [side.version.digest])
        XCTAssertNil(try record(library, team)?.payload.conflicts)
        XCTAssertFalse(try library.vault.listCredentialGroups().contains("SYNTHETIC-TEAM-RENAMED"))
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == team })
        XCTAssertFalse(try groupObject(built.content).present, "this Mac's waiting deletion, on a covering vector")
        try assertFresh(built, over: [side.version.vector, first.version.vector], macs)
    }

    /// R1-6: a second held branch waits behind the first's unsent resolution; R2-2: a held branch waits for a
    /// conflict on the original, whose resolution builds past it, across a restart.
    func testHeldBranchDecisionsAreSerialized() async throws {
        let (library, macs) = try await makeMember()
        let origin = Macs.id("two held branches"), conflicted = Macs.id("conflicted origin")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", origin, ["A": 3], content: Macs.credential("SYNTHETIC-TWO-BR")),
                                   try macs.item("A", conflicted, ["A": 3], content: Macs.credential("SYNTHETIC-CONF"))),
                       [.applied, .applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, conflicted),
                                                   .init(name: "SYNTHETIC-CONF", value: "synthetic-here"), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", conflicted, ["A": 4], content: Macs.credential(
            "SYNTHETIC-CONF", value: "synthetic-x"))), [.conflict])
        _ = try send(library, macs)
        try await macs.remove("B", by: "A")
        let first = try macs.item("B", Macs.id("held branch one"), ["B": 2], kind: .branch, origin: origin,
                                  content: Macs.credential("SYNTHETIC-TWO-BR", value: "one"))
        let second = try macs.item("B", Macs.id("held branch two"), ["B": 3], kind: .branch, origin: origin,
                                   content: Macs.credential("SYNTHETIC-TWO-BR", value: "two"))
        let third = try macs.item("B", Macs.id("held branch three"), ["B": 4], kind: .branch, origin: conflicted,
                                  content: Macs.credential("SYNTHETIC-CONF", value: "three"))
        XCTAssertEqual(try receive(library, macs, first, second, third), [.held, .held, .held])
        func hold(_ digest: SyncDigest) throws -> SyncHold { try XCTUnwrap(try library.vault.syncHolds().first { $0.digest == digest }) }
        XCTAssertFalse(try hold(third.version.digest).isReady, "the conflict on the original comes first")

        try decide(library, try hold(first.version.digest), .discard)
        XCTAssertFalse(try hold(second.version.digest).isReady, "never over an unsent resolution")
        try resolve(library, try conflict(library), .keepThisMacs)
        try restart(library)
        let resolutions = try build(library, macs)
        XCTAssertEqual(Set(resolutions.map(\.itemID)), [origin, conflicted], "both build past the held branches")
        try confirm(library, resolutions)
        XCTAssertTrue(try hold(second.version.digest).isReady)
        XCTAssertTrue(try hold(third.version.digest).isReady)
        try decide(library, try hold(second.version.digest), .discard)
        try decide(library, try hold(third.version.digest), .discard)
        let later = try build(library, macs) + build(library, macs)
        let originResolution = try XCTUnwrap(later.first { $0.itemID == origin && !$0.resolves.isEmpty })
        XCTAssertEqual(Set(originResolution.resolves).contains(second.version.digest), true)
    }

    /// R2-1: a withdrawn branch is no conflict, yet a newer eligible version of it applies, whichever arrives first.
    func testAWithdrawnBranchTakesANewerEligibleVersionInEitherOrder() async throws {
        let (library, macs) = try await makeMember()
        let early = Macs.id("branch newer first"), late = Macs.id("branch withdrawn first")
        var versions: [SyncID: (old: SyncInboundItem, new: SyncInboundItem)] = [:]
        for (origin, name) in [(early, "SYNTHETIC-EARLY"), (late, "SYNTHETIC-LATE")] {
            XCTAssertEqual(try receive(library, macs, try macs.item("A", origin, ["A": 3], content: Macs.credential(name))),
                           [.applied])
            let branch = Macs.id("branch of \(name)")
            versions[origin] = (try macs.item("B", branch, ["B": 2], kind: .branch, origin: origin,
                                              content: Macs.credential(name, value: "old")),
                                try macs.item("B", branch, ["B": 5], kind: .branch, origin: origin,
                                              content: Macs.credential(name, value: "new")))
            XCTAssertEqual(try receive(library, macs, try XCTUnwrap(versions[origin]).old), [.conflict])
        }
        let earlyVersions = try XCTUnwrap(versions[early]), lateVersions = try XCTUnwrap(versions[late])
        XCTAssertEqual(try receive(library, macs, earlyVersions.new), [.conflict])
        try await macs.remove("B", by: "A", listing: [earlyVersions.new.version, lateVersions.new.version])
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncConflicts().map(\.itemID), [early], "the withdrawn branch is no conflict")
        XCTAssertEqual(try receive(library, macs, lateVersions.new), [.conflict])
        XCTAssertEqual(try library.vault.syncHolds(), [], "the newer version covers the withdrawn one")
        XCTAssertEqual(Set(try library.vault.syncConflicts().map(\.itemID)), [early, late])
        XCTAssertEqual(try receive(library, macs, earlyVersions.old, lateVersions.old), [.ignored, .ignored])
    }

    /// R1-9: Keep with a waiting permanent deletion recycles the kept row, as the deletion's branch does elsewhere.
    func testKeepWithAWaitingDeletionRecyclesTheRowAsItsBranchDoes() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("waiting deletion")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-GONE", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-GONE", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertNotNil(try stored(library, id).deletedAt, "the deletion's recycle")
        let built = try build(library, macs)
        let kept = try XCTUnwrap(built.first { $0.itemID == item })
        let branch = try XCTUnwrap(built.first { $0.kind == .branch })
        XCTAssertEqual(branch.meaning, .branchFromDeletion)
        let other = try secondMac(library)
        XCTAssertEqual(try receive(on: other, macs, first, held, arrival(kept), arrival(branch)),
                       [.applied, .held, .applied, .conflict])
        XCTAssertNotNil(try stored(other, try credentialID(other, item)).deletedAt, "recycled on both Macs")
    }

    /// R1-10, R2-4: Discard of a withdrawn deletion whose copy is gone here (restored as a new item, or purged)
    /// builds a covering tombstone and leaves the restored credential alone; a covering deletion over a Hide made on
    /// a withdrawn version retires the Hide's update and keeps the Hide intent.
    func testCoveringVersionsOfAGoneCopyBuild() async throws {
        let (library, macs) = try await makeMember()
        let restored = Macs.id("restored copy"), purged = Macs.id("purged copy"), hidden = Macs.id("hidden copy")
        var deletions: [SyncID: SyncInboundItem] = [:]
        for (item, name) in [(restored, "SYNTHETIC-RESTORED-COPY"), (purged, "SYNTHETIC-PURGED-COPY")] {
            let deletion = try macs.item("B", item, ["A": 3, "B": 2], content: nil)
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(name)),
                                       deletion), [.applied, .applied])
            deletions[item] = deletion
        }
        let restoredID = try credentialID(library, restored), purgedID = try credentialID(library, purged)
        try library.vault.restoreRecycledTextCredential(id: restoredID, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: purgedID, using: .allow)
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", hidden, ["A": 3], content: Macs.credential("SYNTHETIC-HIDDEN-COPY")),
                                   try macs.item("B", hidden, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-HIDDEN-COPY", value: "b"))), [.applied, .applied])
        let hiddenID = try credentialID(library, hidden)
        _ = try build(library, macs)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        for item in [restored, purged] {
            try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == item }), .discard)
        }
        try library.vault.updateCredentialPermission(id: hiddenID, permission: .hidden, using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", hidden, ["A": 5, "B": 2], content: nil)), [.applied])
        XCTAssertFalse(try intents(library).contains { $0.itemID == hidden.rawValue }, "the Hide's update retires")
        XCTAssertTrue(try library.state(hiddenID).hasHideIntent, "kept for a restore")

        let built = try build(library, macs)
        for item in [restored, purged] {
            let tombstone = try XCTUnwrap(built.first { $0.itemID == item })
            XCTAssertEqual(tombstone.meaning, .deletion)
            try assertFresh(tombstone, over: [try XCTUnwrap(deletions[item]).version.vector], macs)
        }
        XCTAssertNil(try stored(library, restoredID).deletedAt)
        XCTAssertEqual(try value(library, restoredID), "synthetic-value", "the restored credential stays")
    }

    /// R2-3: confirming a restriction-only version built while frozen keeps a Keep's covering base.
    func testConfirmingARestrictionKeepsTheCoveringBase() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("frozen keep")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-FROZEN", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        try await macs.remove("B", by: "A")
        let held = try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential(
            "SYNTHETIC-FROZEN", value: "synthetic-b", deletedAt: Date(timeIntervalSince1970: 1_800_000_700)))
        XCTAssertEqual(try receive(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .keep)
        let restriction = try XCTUnwrap(try build(library, macs, frozen: true).first)
        try confirm(library, [restriction])
        let kept = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(kept.content).components.first?.value, .text("synthetic-b"))
        try assertFresh(kept, over: [held.version.vector, first.version.vector, restriction.vector], macs)
    }

    func restart(_ library: SyncPermissionLibrary) throws {
        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
    }
}
