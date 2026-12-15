import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Conflicts at build and on arrival (credential-sync spec → Items → Identical versions, Unsent changes;
/// Receiving, step 7; Conflicts → Concurrent edits, Automatic resolutions, Resolution plans; Permissions →
/// Under a reason, Explicit Hide). Synthetic values only.
final class SyncConflictTests: SyncConflictTestCase {
    private let branchID = Macs.id("branch")

    // MARK: Branches

    /// A pending intent found in conflict is built as this Mac's branch, from its revision with a fresh counter
    /// on its original base; every member then shows the conflict.
    func testAPendingIntentFoundInConflictBecomesThisMacsBranchOnItsOwnBase() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-EDITED")
        let item = remote.version.itemID
        XCTAssertFalse(try conflict(library).isReady, "its side is unsent until a build")
        XCTAssertThrowsError(try resolve(library, try conflict(library), .keepThisMacs)) {
            XCTAssertEqual($0 as? SyncResolutionError, .notReady)
        }

        XCTAssertEqual(try build(library, macs, frozen: true), [], "a freeze holds the branch's content")
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1)
        let branch = try XCTUnwrap(built.first)
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertEqual(branch.originID, item)
        XCTAssertEqual(branch.vector.counter(for: try macs.identity("B").deviceID), 1, "on its own base")
        XCTAssertEqual(branch.vector.compare(other.version.vector), .concurrent)
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-local"))
        XCTAssertEqual(try intents(library), [], "the intent became the branch")
        XCTAssertEqual(try record(library, item)?.payload.ownBranch, branch.itemID.rawValue)
        let shown = try conflict(library)
        XCTAssertEqual(shown.kind, .edit)
        XCTAssertTrue(shown.isReady)
        XCTAssertEqual(shown.otherWriter, try macs.identity("B").deviceID)
        XCTAssertEqual(shown.choices, [.keepThisMacs, .keepTheOthers, .keepBoth])
        XCTAssertEqual(try library.state(id).localChangeLimit, .choicesAndHide)
        XCTAssertEqual(try value(library, id), "synthetic-local")

        XCTAssertEqual(try receive(library, macs, other), [.conflict], "a replay changes nothing")
        XCTAssertEqual(try receive(library, macs, arrival(branch)), [.confirmed], "the branch, fetched back")
        XCTAssertEqual(try build(library, macs), [])

        // A version that dominates the branch, from a Mac that took the resolution in, replaces this Mac's side.
        let later = try macs.item("A", item, ["A": 1, "B": 2, "Here": branch.vector.counter(for: try here(macs))],
                                  content: Macs.credential("SYNTHETIC-EDITED", value: "synthetic-later"))
        XCTAssertEqual(try receive(library, macs, later), [.applied])
        XCTAssertNil(try record(library, item)?.payload.ownBranch)
        XCTAssertEqual(try receive(library, macs, other), [.ignored], "the replaced side's conflict stays closed")
        XCTAssertEqual(try library.vault.syncConflicts(), [], "never a conflict with its own branch")
        XCTAssertEqual(try value(library, id), "synthetic-later")

        let second = try secondMac(library)
        XCTAssertEqual(try receive(on: second, macs, remote, other, arrival(branch)), [.applied, .applied, .conflict])
        let seen = try conflict(second)
        XCTAssertEqual(seen.source, branch.itemID.rawValue)
        XCTAssertEqual(seen.otherWriter, try here(macs))
        XCTAssertEqual(try value(second, try credentialID(second, item)), "synthetic-b")
    }

    /// A version built here and awaiting confirmation that a conflict meets is re-signed as the branch, with
    /// the same vector, and is never sent itself.
    func testABuiltVersionMeetingAConflictIsReSignedAsTheBranchWithItsVector() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-IN-FLIGHT")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-IN-FLIGHT", value: "synthetic-local"),
                                                   using: .allow)
        let sent = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-IN-FLIGHT", value: "synthetic-b"))), [.conflict])
        let branch = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertEqual(branch.vector, sent.vector)
        XCTAssertEqual(branch.content, sent.content)
        XCTAssertEqual(try library.vault.syncBuiltVersions().map(\.bytes), [branch.bytes])
    }

    /// The restrictions an intent carries reach the branch: a recycle, and a permanent deletion, which makes a
    /// branch from a deletion. A Hide made during the conflict is published as a restriction-only version of
    /// this Mac's branch and applies on the other Mac at once.
    func testRestrictionsAnIntentCarriesArePublishedOnThisMacsBranch() async throws {
        let (library, macs) = try await makeMember()
        let (recycledRemote, recycled) = try remoteCredential(library, macs, "SYNTHETIC-RECYCLED")
        try library.vault.deleteTextCredential(id: recycled, using: .allow)
        let (deletedRemote, deleted) = try remoteCredential(library, macs, "SYNTHETIC-DELETED")
        try library.vault.deleteTextCredential(id: deleted, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: deleted, using: .allow)
        for remote in [recycledRemote, deletedRemote] {
            XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
                try XCTUnwrap(try object(remote.version.content)).name, value: "synthetic-b"))), [.conflict])
        }
        let branches = try send(library, macs)
        XCTAssertEqual(branches.map(\.kind), [.branch, .branch])
        XCTAssertNotNil(try object(branches[0].content).deletedAt, "the recycle")
        XCTAssertEqual(branches[1].meaning, .branchFromDeletion)
        let kinds = try library.vault.syncConflicts().map(\.kind)
        XCTAssertEqual(kinds.count, 2)
        XCTAssertTrue(kinds.contains(.edit) && kinds.contains(.deletedHere))

        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-HIDDEN")
        let branch = try XCTUnwrap(try send(library, macs).first)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(restriction.itemID, branch.itemID)
        XCTAssertEqual(restriction.kind, .branch)
        XCTAssertEqual(restriction.vector.compare(branch.vector), .dominates)
        XCTAssertEqual(try object(restriction.content).permission, .hidden)
        XCTAssertEqual(try object(restriction.content).components.first?.value, .text("synthetic-local"))
        XCTAssertEqual(try intents(library).filter { $0.credentialID == id }, [], "the branch carries all of it")

        let second = try secondMac(library)
        try receive(on: second, macs, remote, other, arrival(branch))
        XCTAssertEqual(try receive(on: second, macs, arrival(restriction)), [.conflict])
        XCTAssertEqual(try second.row(try credentialID(second, remote.version.itemID)), .hidden, "at once")
    }

    // MARK: Automatic resolutions

    /// Identical content keeps this Mac's own with a dominating vector; a difference only in the permission takes
    /// the stricter; two deletions keep this Mac's. Each is saved instead of a branch and closes the conflict.
    func testAutomaticResolutionsAreSavedInsteadOfABranch() async throws {
        let (library, macs) = try await makeMember()
        var conflicts: [(remote: SyncInboundItem, other: SyncInboundItem, id: String)] = []
        for (name, permission) in [("SYNTHETIC-SAME", CredentialPermission.ask), ("SYNTHETIC-STRICTER", .hidden)] {
            let (remote, id) = try remoteCredential(library, macs, name)
            _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-same"), using: .allow)
            let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
                name, value: "synthetic-same", permission: permission))
            XCTAssertEqual(try receive(library, macs, other), [.conflict])
            conflicts.append((remote, other, id))
        }
        let (gone, goneID) = try remoteCredential(library, macs, "SYNTHETIC-GONE")
        try library.vault.deleteTextCredential(id: goneID, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: goneID, using: .allow)
        let tombstone = try macs.item("B", gone.version.itemID, ["B": 2], content: nil)
        XCTAssertEqual(try receive(library, macs, tombstone), [.conflict])

        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.kind), [.credential, .credential, .credential], "no branch")
        for (version, conflict) in zip(built, conflicts) {
            XCTAssertEqual(version.itemID, conflict.remote.version.itemID)
            XCTAssertEqual(version.vector.compare(conflict.other.version.vector), .dominates)
            XCTAssertNil(try record(library, version.itemID)?.payload.conflicts)
            XCTAssertEqual(try library.state(conflict.id).localChangeLimit, .none)
        }
        XCTAssertEqual(try object(built[0].content).permission, .ask, "identical: its own")
        XCTAssertEqual(try object(built[1].content).permission, .hidden, "the stricter permission")
        XCTAssertEqual(try library.state(conflicts[1].id).base, .hidden)
        XCTAssertEqual(built[2].meaning, .deletion)
        XCTAssertEqual(built[2].vector.compare(tombstone.version.vector), .dominates)
        XCTAssertEqual(try library.vault.syncConflicts(), [])

        let second = try secondMac(library)
        for conflict in conflicts { try receive(on: second, macs, conflict.remote, conflict.other) }
        try receive(on: second, macs, gone, tombstone)
        XCTAssertEqual(try second.vault.applySyncItems(built.map { arrival($0) }, context: macs.context()),
                       [.applied, .applied, .applied], "each dominates the other side")
    }

    // MARK: Local-only conflicts

    /// Astra R2-4 and the T7a planner note: an oversized side is a local-only conflict, shown here alone; edits
    /// to its revision and a Hide are taken, any other permission choice, a recycle and a permanent deletion are
    /// refused; an edit that makes it fit builds the branch, and the conflict is published.
    func testAnOversizedSideIsALocalOnlyConflictUntilAnEditMakesItFit() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE")
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-large",
                                                                 privateNotes: notes), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-LARGE", value: "synthetic-b"))), [.conflict])
        XCTAssertEqual(try build(library, macs), [], "no branch, and nothing over the other side")
        let shown = try conflict(library)
        XCTAssertTrue(shown.isLocalOnly)
        XCTAssertTrue(shown.isReady)
        XCTAssertEqual(shown.choices, [.keepThisMacs, .keepTheOthers])
        XCTAssertEqual(try library.state(id).localChangeLimit, .localOnlyConflict)
        assertRefused(try library.vault.deleteTextCredential(id: id, using: .allow), "a recycle")
        assertRefused(try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow), "Allow")
        XCTAssertFalse(try allowsRemoval(library, id), "a permanent deletion and a purge")

        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-smaller"),
                                                   using: .allow)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let branch = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-smaller"))
        XCTAssertEqual(try object(branch.content).permission, .hidden)
        XCTAssertFalse(try conflict(library).isLocalOnly)
        XCTAssertEqual(try library.state(id).localChangeLimit, .choicesAndHide)
    }

    // MARK: Unknown sides

    /// An unknown item's update or tombstone on no base meets the library's version as a conflict, and its branch
    /// carries this Mac's entry alone; the resolution's base is the pointwise maximum all the same.
    func testAnUnknownItemsUpdateOrTombstoneOnNoBaseBuildsItsBranch() async throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let macs = try SyncApplyMacs(libraryID: library.libraryID)
        try await macs.found("A", adding: ["B", "Here"])
        try library.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
        let untouched = try library.create("SYNTHETIC-UNTOUCHED", .ask)
        let deleted = try library.create("SYNTHETIC-UNKNOWN-GONE", .ask)
        try library.bind([untouched, deleted], as: .arrival(remote: .ask))
        let items = try Dictionary(uniqueKeysWithValues: library.boundRecords().map { ($0.credentialID, $0.itemID) })
        try library.vault.deleteTextCredential(id: deleted, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: deleted, using: .allow)
        for (id, name) in [(untouched, "SYNTHETIC-UNTOUCHED"), (deleted, "SYNTHETIC-UNKNOWN-GONE")] {
            XCTAssertEqual(try receive(library, macs, try macs.item("B", try XCTUnwrap(items[id]), ["B": 1],
                                                                    content: Macs.credential(name, value: "synthetic-b"))),
                           [.conflict])
        }
        let branches = try send(library, macs)
        XCTAssertEqual(branches.count, 2)
        for branch in branches {
            XCTAssertEqual(branch.vector.entries.map(\.device), [try here(macs)], "no base")
        }
        XCTAssertEqual(Set(branches.map(\.meaning)), [.branch, .branchFromDeletion])

        let shown = try XCTUnwrap(try library.vault.syncConflicts().first { $0.credentialID == untouched })
        try resolve(library, shown, .keepTheOthers)
        XCTAssertEqual(try value(library, untouched), "synthetic-b")
        let resolution = try XCTUnwrap(try build(library, macs).first { $0.itemID == shown.itemID })
        XCTAssertEqual(resolution.vector.counter(for: try macs.identity("B").deviceID), 1)
        XCTAssertGreaterThan(resolution.vector.counter(for: try here(macs)),
                             try XCTUnwrap(branches.first { $0.originID == shown.itemID }).vector.counter(for: try here(macs)))
    }
}
