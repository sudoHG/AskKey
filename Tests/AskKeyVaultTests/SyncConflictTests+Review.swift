import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the cross-review of #462 on the conflict side: this Mac's own branch and its cleanup in every
/// order, the side a pending change publishes, unknown items, a freeze, and a Hide during a local-only conflict.
/// Synthetic values only.
extension SyncConflictTests {
    // MARK: This Mac's branch and its cleanup (Fable R1-1, R2-1; Astra R1-1)

    /// A cleanup before its resolution releases this Mac's branch; the other side, offered again, applies, then
    /// the resolution, and a later edit builds in full.
    func testACleanupBeforeItsResolutionReleasesThisMacsBranch() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-CLEANUP-FIRST")
        let item = remote.version.itemID
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                         value: "synthetic-resolved")
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertNil(try record(library, item)?.payload.ownBranch)
        XCTAssertEqual(try value(library, id), "synthetic-b", "the other side, offered again, applies")
        XCTAssertEqual(try receive(library, macs, resolution), [.applied])
        XCTAssertEqual(try value(library, id), "synthetic-resolved")
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertNil(try record(library, item)?.payload.conflicts)

        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-CLEANUP-FIRST", value: "synthetic-later"),
                                                   using: .allow)
        let later = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(later.itemID, item)
        XCTAssertEqual(try object(later.content).components.first?.value, .text("synthetic-later"), "in full")
        try assertFresh(later, over: [resolution.version.vector], macs)
    }

    /// A Hide built on this Mac's branch, then a resolution naming the branch's older digest: the resolution meets
    /// it as a conflict, the cleanup closes the branch, and the resolution applies, with Hidden published over it.
    func testAResolutionNamingAnOlderDigestOfThisMacsBranchAppliesAfterItsCleanup() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-HIDDEN-ORDER")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first)
        XCTAssertEqual(hidden.itemID, branch.itemID)
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                         value: "synthetic-resolved")
        XCTAssertEqual(try receive(library, macs, resolution), [.conflict])
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try value(library, id), "synthetic-resolved")
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        let republished = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(republished.itemID, remote.version.itemID)
        XCTAssertEqual(try object(republished.content).permission, .hidden)
        try assertFresh(republished, over: [resolution.version.vector], macs)
    }

    /// An unsent Hide, then the resolution and its cleanup in one fetch: the pending Hide takes the branch's
    /// content as its revision, and its side meets the resolution again, here as an automatic resolution.
    func testAnUnsentHideThenTheResolutionAndCleanupInOneFetchIsNeverStranded() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-UNSENT")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                         value: "synthetic-local")
        XCTAssertEqual(try receive(library, macs, resolution, cleanup), [.conflict, .closedBranch])
        XCTAssertNil(try record(library, remote.version.itemID)?.payload.ownBranch)
        XCTAssertEqual(try object(try intent(library, credential: id).revision).components.first?.value,
                       .text("synthetic-local"), "the branch's content")
        let resolved = try XCTUnwrap(try build(library, macs).first { $0.itemID == remote.version.itemID })
        XCTAssertEqual(resolved.kind, .credential)
        XCTAssertEqual(try object(resolved.content).permission, .hidden, "the stricter")
        try assertFresh(resolved, over: [resolution.version.vector, branch.vector], macs)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
    }

    /// Fable R1-11: once a version that dominates this Mac's branch applies, the branch no longer limits builds,
    /// even before its cleanup arrives.
    func testAReleasedBranchNoLongerHoldsBackTheOriginal() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-RELEASED")
        let later = try macs.item("A", remote.version.itemID, ["A": 1, "B": 2, "Here": branch.vector.counter(for: try here(macs))],
                                  content: Macs.credential("SYNTHETIC-RELEASED", value: "synthetic-later"))
        XCTAssertEqual(try receive(library, macs, later), [.applied])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-RELEASED", value: "synthetic-edit"),
                                                   using: .allow)
        let edit = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(edit.itemID, remote.version.itemID)
        XCTAssertEqual(try object(edit.content).components.first?.value, .text("synthetic-edit"), "not a restriction")
    }

    // MARK: What a pending change publishes (Fable R1-2, Astra R1-9)

    /// A restore, a recycle after an edit, and an edit with the setting off over an Allow base, each unsent when
    /// another Mac's branch arrives: Keep This Mac's publishes what the pending change would.
    func testKeepThisMacsPublishesWhatThePendingChangeWould() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let (restored, restoredID) = try remoteCredential(library, macs, "SYNTHETIC-RESTORED")
        try library.vault.deleteTextCredential(id: restoredID, using: .allow)
        try send(library, macs)
        try library.vault.restoreRecycledTextCredential(id: restoredID, using: .allow)
        let (recycled, recycledID) = try remoteCredential(library, macs, "SYNTHETIC-RECYCLED-EDIT")
        _ = try library.vault.updateTextCredential(id: recycledID, .init(name: "SYNTHETIC-RECYCLED-EDIT", value: "synthetic-edit"),
                                                   using: .allow)
        try library.vault.deleteTextCredential(id: recycledID, using: .allow)
        let (allowed, allowedID) = try remoteCredential(library, macs, "SYNTHETIC-ALLOWED")
        try library.vault.updateCredentialPermission(id: allowedID, permission: .allowed, using: .allow)
        _ = try library.vault.updateTextCredential(id: allowedID, .init(name: "SYNTHETIC-ALLOWED", value: "synthetic-edit",
                                                                        permission: .allowed), using: .allow)
        let pending = [(restored, restoredID), (recycled, recycledID), (allowed, allowedID)]
        for (remote, _) in pending {
            let name = try object(remote.version.content).name
            let branch = try macs.item("A", Macs.id("branch \(name)"), ["A": 1, "B": 1], kind: .branch,
                                       origin: remote.version.itemID, content: Macs.credential(name, value: "synthetic-a"))
            XCTAssertEqual(try receive(library, macs, branch), [.conflict])
            try resolve(library, try conflict(library, source: branch.version.itemID.rawValue), .keepThisMacs)
        }
        let built = try build(library, macs)
        var resolved: [String: BackupSnapshot.Credential] = [:]
        for (remote, id) in pending {
            resolved[id] = try object(try XCTUnwrap(built.first { $0.itemID == remote.version.itemID }).content)
        }
        XCTAssertNil(resolved[restoredID]?.deletedAt, "the restore stands")
        XCTAssertEqual(try library.vault.listTextCredentials().contains { $0.id == restoredID }, true)
        XCTAssertNotNil(resolved[recycledID]?.deletedAt, "the recycle stands")
        XCTAssertEqual(resolved[recycledID]?.components.first?.value, .text("synthetic-edit"))
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().contains { $0.id == recycledID }, true)
        XCTAssertEqual(resolved[allowedID]?.permission, .ask, "with the setting off, this Mac's Allow never leaves")
        XCTAssertEqual(try library.row(allowedID), .allowed)
    }

    // MARK: Unknown items (Astra R1-8)

    /// An unknown item records its own content before a conflicting arrival's recycle or shorter expiry reaches
    /// its row, so its side never carries them.
    func testAnUnknownItemsSideNeverCarriesTheArrivalsRestrictions() async throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let macs = try SyncApplyMacs(libraryID: library.libraryID)
        try await macs.found("A", adding: ["B", "Here"])
        try library.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
        let deleted = try library.create("SYNTHETIC-UNKNOWN-DELETED", .ask)
        let expiring = try library.create("SYNTHETIC-UNKNOWN-EXPIRING", .ask)
        try library.bind([deleted, expiring], as: .arrival(remote: .ask))
        let items = try Dictionary(uniqueKeysWithValues: library.boundRecords().map { ($0.credentialID, $0.itemID) })
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", try XCTUnwrap(items[deleted]), ["B": 1], content: nil),
                                   try macs.item("B", try XCTUnwrap(items[expiring]), ["B": 1], content: Macs.credential(
                                       "SYNTHETIC-UNKNOWN-EXPIRING", value: "synthetic-b", expiresAt: expiry))),
                       [.conflict, .conflict])
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [deleted], "the row takes the recycle")
        XCTAssertEqual(try stored(library, expiring).expiresAt, sharedDateFormatter.string(from: expiry))
        XCTAssertNil(try intent(library, credential: deleted).recycledAt)
        XCTAssertNil(try object(try intent(library, credential: deleted).revision).deletedAt)
        XCTAssertNil(try object(try intent(library, credential: expiring).revision).expiresAt)
        for branch in try send(library, macs) {
            XCTAssertNil(try object(branch.content).deletedAt)
            XCTAssertNil(try object(branch.content).expiresAt)
        }
    }

    // MARK: A freeze (Fable R1-4)

    /// A frozen Mac keeps a conflicting resolution that names a branch staged: the branch and its cap stay until
    /// the thaw.
    func testAFrozenMacClosesNoBranchForAConflictingResolution() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("origin"), branchID = Macs.id("branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-FROZEN-RACE", permission: .allowed))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-FROZEN-RACE", value: "synthetic-c", permission: .hidden))
        let newer = try macs.item("A", item, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-FROZEN-RACE", value: "newer"))
        try apply(library, macs, original, branch, newer)
        let id = try credentialID(library, item)
        let resolution = try macs.item("B", item, ["B": 2, "C": 1], resolves: [original.version.digest, branch.version.digest],
                                       content: Macs.credential("SYNTHETIC-FROZEN-RACE", value: "resolved"))
        XCTAssertEqual(try apply(library, macs, resolution, frozen: true), [.restricted])
        XCTAssertNotEqual(try record(library, branchID)?.payload.closed, true)
        XCTAssertEqual(try library.row(id), .hidden, "the branch's cap stays")
        XCTAssertEqual(try apply(library, macs, resolution), [.conflict], "offered again after the thaw")
        XCTAssertEqual(try record(library, branchID)?.payload.closed, true)
    }

    // MARK: A Hide during a local-only conflict (planner's decision; Astra R2-3)

    /// A Hide during a local-only conflict is published at once over the other side, whose confirmed version then
    /// stands for it; an edit of the oversized revision keeps the other side's shorter expiry in the row; and both
    /// choices still work. Keep the Other's makes the confirmed Hidden stand-in current, which fulfils the Hide
    /// (#467 Astra R1-3 = Fable R1-5).
    func testAHideDuringALocalOnlyConflictIsPublishedOverTheOtherSide() async throws {
        for choice in [SyncResolutionChoice.keepThisMacs, .keepTheOthers] {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE-HIDE")
        let item = remote.version.itemID
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE-HIDE", value: "synthetic-large",
                                                                 privateNotes: notes), using: .allow)
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        let other = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-LARGE-HIDE", value: "synthetic-b",
                                                                                 expiresAt: expiry))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertTrue(try conflict(library).isLocalOnly)

        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE-HIDE", value: "synthetic-larger",
                                                                 privateNotes: notes + "m"), using: .allow)
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: expiry), "the shorter expiry stays")
        XCTAssertNil(try object(try intent(library, credential: id).revision).expiresAt, "the revision is the person's")

        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try listed(library, item), other.version.digest, "CloudKit has the other side")
        XCTAssertEqual(hidden.itemID, item)
        XCTAssertEqual(hidden.kind, .credential)
        try assertFresh(hidden, over: [other.version.vector], macs)
        XCTAssertEqual(try object(hidden.content).permission, .hidden)
        XCTAssertEqual(try object(hidden.content).components.first?.value, .text("synthetic-b"), "its content unchanged")
        XCTAssertEqual(try intent(library, credential: id).base?.digest, remote.version.digest.rawValue)
        try confirm(library, [hidden])
        XCTAssertEqual(try record(library, item)?.payload.conflicts?.map(\.bytes), [hidden.bytes])
        XCTAssertEqual(try listed(library, item), hidden.digest, "and now the Hide")
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: hidden.digest.rawValue, cap: .hidden, isLocalOnly: true)])
        XCTAssertEqual(try record(library, item)?.payload.applied?.bytes, remote.version.bytes)
        XCTAssertEqual(try intent(library, credential: id).base?.digest, remote.version.digest.rawValue, "left alone")
        XCTAssertEqual(try build(library, macs), [], "published once")

        let second = try secondMac(library)
        XCTAssertEqual(try receive(on: second, macs, remote, other, arrival(hidden)), [.applied, .applied, .applied])
        XCTAssertEqual(try second.row(try credentialID(second, item)), .hidden, "at once")

        try resolve(library, try conflict(library), choice)
        XCTAssertEqual(try record(library, item)?.payload.applied?.bytes, hidden.bytes)
        if choice == .keepThisMacs {
            XCTAssertEqual(try intent(library, credential: id).base?.vector(),
                           try hidden.vector.merged(with: remote.version.vector))
            XCTAssertEqual(try value(library, id), "synthetic-larger")
        } else {
            XCTAssertEqual(try intents(library), [], "nothing to publish")
            XCTAssertEqual(try value(library, id), "synthetic-b")
            XCTAssertFalse(try library.state(id).hasHideIntent, "the Hidden stand-in is current")
            XCTAssertEqual(try library.row(id), .hidden)
        }
        }
    }

    /// The other side of an ordinary conflict is listed from its arrival on, also once this Mac's branch is saved. One
    /// that is concurrent with the version applied here is not: this Mac's own version, saved before, is.
    func testAHeadListsTheOtherSideOnlyIfItIsTheNewer() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, _) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-OTHER-SIDE")
        XCTAssertEqual(try listed(library, remote.version.itemID), other.version.digest)
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        XCTAssertEqual(try listed(library, remote.version.itemID), other.version.digest)
        XCTAssertEqual(try listed(library, branch.itemID), branch.digest)

        let (item, id) = try remoteCredential(library, macs, "SYNTHETIC-CONCURRENT")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-CONCURRENT", value: "synthetic-local"), using: .allow)
        let own = try XCTUnwrap(try send(library, macs).first { $0.itemID == item.version.itemID })
        let late = try macs.item("B", own.itemID, ["B": 2], content: Macs.credential("SYNTHETIC-CONCURRENT", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, late), [.conflict])
        XCTAssertEqual(try listed(library, own.itemID), own.digest)
    }
}
