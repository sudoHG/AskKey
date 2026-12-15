import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Resolution plans and cleanup tombstones (credential-sync spec → Conflicts → Resolution plans; Delete versus
/// edit; Permissions, the table; Where the gates apply). Synthetic values only.
final class SyncResolutionTests: SyncConflictTestCase {
    /// Keep This Mac's saves the resolution on the original, on the pointwise maximum of both sides plus a fresh
    /// entry and naming both digests, then, once CloudKit confirmed it, the branch's cleanup tombstone. Another
    /// Mac converges with the resolution, or with the cleanup alone.
    func testKeepThisMacsSavesTheResolutionThenTheCleanupOnceConfirmed() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-KEEP")
        let branch = try XCTUnwrap(try send(library, macs).first)
        let shown = try conflict(library)
        assertRefused(try resolve(library, shown, .keepThisMacs, using: .deny), "no fresh authentication",
                      as: .managementAuthenticationRequired)
        XCTAssertThrowsError(try resolve(library, shown, .keepTheEdit)) {
            XCTAssertEqual($0 as? SyncResolutionError, .choiceNotOffered)
        }
        library.vault.endManagementSession()
        assertRefused(try resolve(library, shown, .keepThisMacs), "no management session",
                      as: .managementAuthenticationRequired)
        try library.vault.beginManagementSession(using: .allow)

        try resolve(library, shown, .keepThisMacs)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.state(id).localChangeLimit, .none)
        XCTAssertEqual(try value(library, id), "synthetic-local")
        XCTAssertEqual(try record(library, branch.itemID)?.payload.closed, true)
        XCTAssertThrowsError(try resolve(library, shown, .keepThisMacs)) {
            XCTAssertEqual($0 as? SyncResolutionError, .notOpen)
        }

        let resolution = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(resolution.itemID, remote.version.itemID)
        XCTAssertEqual(resolution.meaning, .resolution)
        XCTAssertEqual(resolution.resolves, [other.version.digest, branch.digest].sorted())
        XCTAssertEqual(resolution.vector.compare(other.version.vector), .dominates)
        XCTAssertEqual(resolution.vector.compare(branch.vector), .dominates)
        XCTAssertEqual(try object(resolution.content).components.first?.value, .text("synthetic-local"))
        XCTAssertEqual(try build(library, macs), [], "the cleanup waits for the resolution's confirmation")

        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
        try confirm(library, [resolution])
        let cleanup = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(cleanup.itemID, branch.itemID)
        XCTAssertEqual(cleanup.meaning, .cleanup)
        XCTAssertEqual(cleanup.originID, remote.version.itemID)
        XCTAssertEqual(cleanup.resolves, resolution.resolves)
        XCTAssertEqual(cleanup.vector.compare(branch.vector), .dominates)
        XCTAssertEqual(cleanup.vector.compare(resolution.vector), .dominates)
        XCTAssertEqual(try build(library, macs), [], "the plan is done")

        let skipping = try secondMac(library)
        XCTAssertEqual(try receive(on: skipping, macs, remote, other, arrival(branch)), [.applied, .applied, .conflict])
        XCTAssertEqual(try receive(on: skipping, macs, arrival(cleanup)), [.closedBranch], "a skipped resolution")
        XCTAssertEqual(try skipping.vault.syncConflicts(), [])
        XCTAssertEqual(try receive(on: skipping, macs, arrival(resolution)), [.applied])
        XCTAssertEqual(try value(skipping, try credentialID(skipping, remote.version.itemID)), "synthetic-local")
    }

    /// Keep the Other's takes the branch's version here and publishes its content unchanged; an outstanding Hide
    /// intent makes it carry Hidden.
    func testKeepTheOthersTakesTheOtherVersionAndCarriesAnOutstandingHide() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-OTHERS")
        let branchID = Macs.id("branch")
        let branch = try macs.item("A", branchID, ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                   content: Macs.credential("SYNTHETIC-OTHERS", value: "synthetic-a", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try send(library, macs)
        let shown = try conflict(library)
        XCTAssertEqual(shown.source, branchID.rawValue)
        try resolve(library, shown, .keepTheOthers)
        XCTAssertEqual(try value(library, id), "synthetic-a")
        XCTAssertEqual(try library.row(id), .hidden, "the Hide intent stays")

        let resolution = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(resolution.itemID, remote.version.itemID)
        XCTAssertEqual(try object(resolution.content).components.first?.value, .text("synthetic-a"))
        XCTAssertEqual(try object(resolution.content).permission, .hidden)
        XCTAssertTrue(resolution.resolves.contains(branch.version.digest))
        try confirm(library, [resolution])
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden), "fulfilled")
        let cleanup = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(cleanup.itemID, branchID)
        XCTAssertEqual(cleanup.meaning, .cleanup)
    }

    /// Keep Both saves the other version as a new item named `<name> (from <Mac>)`, numbered against the name index,
    /// before the resolution; interrupted after each step, the plan repeats with the same items.
    func testKeepBothSavesTheOtherAsANewItemFirstAndSurvivesARestartAfterEachStep() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-BOTH")
        let taken = try library.create("SYNTHETIC-BOTH (from B)", .ask)
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        try resolve(library, try conflict(library), .keepBoth)
        let copy = try XCTUnwrap(try library.vault.listTextCredentials().first { $0.name == "SYNTHETIC-BOTH (from B 2)" })
        XCTAssertEqual(try value(library, copy.id), "synthetic-b")
        XCTAssertEqual(try value(library, id), "synthetic-local")
        let newItem = try XCTUnwrap(try library.boundRecords().first { $0.credentialID == copy.id }?.itemID)

        try restart(library)
        let first = try build(library, macs)
        XCTAssertEqual(first.map(\.itemID), [newItem], "the resolution waits for the new item")
        XCTAssertEqual(try object(first.first?.content).name, "SYNTHETIC-BOTH (from B 2)")
        try restart(library)
        XCTAssertEqual(try build(library, macs), [], "nothing until it is confirmed")
        try confirm(library, first)

        try restart(library)
        let resolution = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(resolution.itemID, remote.version.itemID)
        XCTAssertEqual(try object(resolution.content).components.first?.value, .text("synthetic-local"))
        try confirm(library, [resolution])
        try restart(library)
        let cleanup = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(cleanup.itemID, branch.itemID)
        XCTAssertEqual(cleanup.resolves, resolution.resolves)
        XCTAssertNotNil(try library.vault.listTextCredentials().first { $0.id == taken })
    }

    // MARK: Delete versus edit

    /// Deleted on another Mac, changed here: Keep the Edit moves this Mac's credential to a new item, created here,
    /// and the original takes a resolution that deletes; Accept the Deletion recycles it here.
    func testDeletedThereKeepTheEditOrAcceptTheDeletion() async throws {
        let (library, macs) = try await makeMember()
        var ids: [String] = [], items: [SyncID] = [], tombstones: [SyncInboundItem] = []
        for name in ["SYNTHETIC-KEPT-EDIT", "SYNTHETIC-ACCEPTED"] {
            let (remote, id) = try remoteCredential(library, macs, name)
            _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-local"), using: .allow)
            let tombstone = try macs.item("B", remote.version.itemID, ["B": 2], content: nil)
            XCTAssertEqual(try receive(library, macs, tombstone), [.conflict])
            tombstones.append(tombstone)
            XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id).contains(id), true,
                           "the deletion's recycle stays while the conflict is open")
            ids.append(id)
            items.append(remote.version.itemID)
        }
        let branches = try send(library, macs)
        let shown = try library.vault.syncConflicts()
        XCTAssertEqual(shown.map(\.kind), [.deletedThere, .deletedThere])
        XCTAssertEqual(shown.first?.choices, [.keepTheEdit, .acceptTheDeletion])
        try resolve(library, try XCTUnwrap(shown.first { $0.itemID == items[0] }), .keepTheEdit)
        try resolve(library, try XCTUnwrap(shown.first { $0.itemID == items[1] }), .acceptTheDeletion)

        XCTAssertEqual(try library.vault.listTextCredentials().map(\.id), [ids[0]], "restored, under a new item")
        XCTAssertEqual(try value(library, ids[0]), "synthetic-local")
        XCTAssertNil(try record(library, items[0])?.credentialID)
        XCTAssertEqual(try record(library, items[0])?.payload.deleted, true)
        XCTAssertNotEqual(try library.boundRecords().first { $0.credentialID == ids[0] }?.itemID, items[0])
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [ids[1]])

        let first = try build(library, macs)
        XCTAssertEqual(first.map(\.meaning), [.version, .deletingResolution], "the new item, then the accepted deletion")
        XCTAssertFalse(first.contains { $0.itemID == items[0] }, "the edit's resolution waits for its new item")
        try confirm(library, first)
        let rest = try send(library, macs)
        XCTAssertEqual(Set(rest.map(\.meaning)), [.deletingResolution, .cleanup])
        let deleting = try XCTUnwrap(rest.first { $0.itemID == items[0] })
        let edit = try XCTUnwrap(branches.first { $0.originID == items[0] })
        XCTAssertEqual(deleting.resolves, [tombstones[0].version.digest, edit.digest].sorted())
        XCTAssertEqual(deleting.vector.compare(edit.vector), .dominates)
        XCTAssertEqual(try build(library, macs).map(\.meaning), [.cleanup])
    }

    /// Deleted here, changed on another Mac: Keep the Edit creates a new item from the other's edit; Accept the
    /// Deletion keeps this Mac's deletion as a resolution that deletes.
    func testDeletedHereKeepTheEditOrAcceptTheDeletion() async throws {
        let (library, macs) = try await makeMember()
        var items: [SyncID] = []
        for name in ["SYNTHETIC-BACK", "SYNTHETIC-STAYS-GONE"] {
            let (remote, id) = try remoteCredential(library, macs, name)
            try library.vault.deleteTextCredential(id: id, using: .allow)
            try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
            XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
                name, value: "synthetic-b"))), [.conflict])
            items.append(remote.version.itemID)
        }
        let branches = try send(library, macs)
        XCTAssertEqual(branches.map(\.meaning), [.branchFromDeletion, .branchFromDeletion])
        let shown = try library.vault.syncConflicts()
        XCTAssertEqual(shown.map(\.kind), [.deletedHere, .deletedHere])
        try resolve(library, try XCTUnwrap(shown.first { $0.itemID == items[0] }), .keepTheEdit)
        try resolve(library, try XCTUnwrap(shown.first { $0.itemID == items[1] }), .acceptTheDeletion)
        let back = try XCTUnwrap(try library.vault.listTextCredentials().first)
        XCTAssertEqual(back.name, "SYNTHETIC-BACK")
        XCTAssertEqual(try value(library, back.id), "synthetic-b")
        XCTAssertEqual(try library.vault.listTextCredentials().count, 1)

        let first = try send(library, macs)
        XCTAssertEqual(first.map(\.meaning), [.version, .deletingResolution])
        let second = try send(library, macs)
        XCTAssertEqual(Set(second.map(\.meaning)), [.deletingResolution, .cleanup])
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.cleanup])
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])
    }

    // MARK: Local-only conflicts

    /// A local-only conflict ends here alone: Keep This Mac's keeps the oversized change on the other side's base,
    /// which only its restrictions ever leave; Keep the Other's drops it.
    func testALocalOnlyConflictEndsHereAlone() async throws {
        let (library, macs) = try await makeMember()
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        var conflicts: [(other: SyncInboundItem, id: String)] = []
        for name in ["SYNTHETIC-KEEP-LARGE", "SYNTHETIC-DROP-LARGE"] {
            let (remote, id) = try remoteCredential(library, macs, name)
            _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-large", privateNotes: notes),
                                                       using: .allow)
            let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(name, value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, other), [.conflict])
            conflicts.append((other, id))
        }
        XCTAssertEqual(try build(library, macs), [])
        let shown = try library.vault.syncConflicts()
        XCTAssertThrowsError(try resolve(library, try XCTUnwrap(shown.first), .keepBoth)) {
            XCTAssertEqual($0 as? SyncResolutionError, .choiceNotOffered)
        }
        try resolve(library, try XCTUnwrap(shown.first { $0.credentialID == conflicts[0].id }), .keepThisMacs)
        try resolve(library, try XCTUnwrap(shown.first { $0.credentialID == conflicts[1].id }), .keepTheOthers)
        XCTAssertEqual(try library.vault.syncConflicts(), [])

        XCTAssertEqual(try value(library, conflicts[0].id), "synthetic-large")
        let kept = try record(library, conflicts[0].other.version.itemID)
        XCTAssertEqual(kept?.payload.applied?.bytes, conflicts[0].other.version.bytes, "the other side's base")
        XCTAssertEqual(try intent(library, credential: conflicts[0].id).base?.digest, conflicts[0].other.version.digest.rawValue)
        XCTAssertEqual(try library.vault.syncCredentialsNotSynced(writer: try here(macs)), [conflicts[0].id: .tooLarge])

        XCTAssertEqual(try value(library, conflicts[1].id), "synthetic-b")
        XCTAssertEqual(try intents(library).filter { $0.credentialID == conflicts[1].id }, [])
        try library.vault.updateCredentialPermission(id: conflicts[0].id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(restriction.vector.compare(conflicts[0].other.version.vector), .dominates)
        XCTAssertEqual(try object(restriction.content).components.first?.value, .text("synthetic-b"),
                       "only its restrictions leave this Mac")
    }

    // MARK: Collisions

    /// Rename and Keep Both save the held credential under another name; Discard keeps this Mac's: its own version
    /// of the item with a covering vector, or with none a tombstone. Each is decided once.
    func testCollisionChoicesRenameKeepBothOrDiscard() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-NAME", .ask)
        let renamed = Macs.id("renamed"), both = Macs.id("both"), dropped = Macs.id("dropped"), own = Macs.id("own")
        var held: [SyncID: SyncInboundItem] = [:]
        for item in [renamed, both, dropped] {
            held[item] = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-NAME", value: "synthetic-b"))
        }
        XCTAssertEqual(try receive(library, macs, try macs.item("B", own, ["B": 1], content: Macs.credential("SYNTHETIC-OWN"))),
                       [.applied])
        let ownID = try credentialID(library, own)
        held[own] = try macs.item("B", own, ["B": 2], content: Macs.credential("SYNTHETIC-NAME", value: "synthetic-renamed"))
        for item in [renamed, both, dropped, own] {
            XCTAssertEqual(try receive(library, macs, try XCTUnwrap(held[item])), [.collision])
        }
        XCTAssertEqual(try library.vault.syncCollisions().count, 4)
        XCTAssertEqual(try library.vault.syncCollisions().first { $0.itemID == own }?.credentialID, ownID)
        func choose(_ item: SyncID, _ choice: SyncCollisionChoice) throws {
            try library.vault.resolveSyncCollision(itemID: item, digest: try XCTUnwrap(held[item]).version.digest,
                                                   choice: choice, renameSuffix: { $0 == 1 ? "(from B)" : "(from B \($0))" },
                                                   using: .allow)
        }
        try choose(renamed, .rename("SYNTHETIC-RENAMED"))
        try choose(both, .keepBoth)
        try choose(dropped, .discard)
        try choose(own, .discard)
        XCTAssertEqual(try library.vault.syncCollisions(), [])
        XCTAssertThrowsError(try choose(renamed, .discard)) { XCTAssertEqual($0 as? SyncResolutionError, .notOpen) }
        XCTAssertEqual(Set(try library.vault.listTextCredentials().map(\.name)),
                       ["SYNTHETIC-NAME", "SYNTHETIC-RENAMED", "SYNTHETIC-NAME (from B)", "SYNTHETIC-OWN"])
        XCTAssertEqual(try library.state(ownID).reasons, [], "the collision's reason lifts")

        let built = try build(library, macs)
        for item in [renamed, both, dropped, own] {
            let version = try XCTUnwrap(built.first { $0.itemID == item })
            XCTAssertEqual(version.vector.compare(try XCTUnwrap(held[item]).version.vector), .dominates, "covering")
        }
        XCTAssertEqual(try object(built.first { $0.itemID == renamed }?.content).name, "SYNTHETIC-RENAMED")
        XCTAssertEqual(try object(built.first { $0.itemID == both }?.content).name, "SYNTHETIC-NAME (from B)")
        XCTAssertEqual(built.first { $0.itemID == dropped }?.meaning, .deletion)
        XCTAssertEqual(try object(built.first { $0.itemID == own }?.content).name, "SYNTHETIC-OWN")
        XCTAssertEqual(try receive(library, macs, try XCTUnwrap(held[renamed])), [.ignored], "decided once")
    }

    private func restart(_ library: SyncPermissionLibrary) throws {
        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
    }
}
