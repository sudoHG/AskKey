import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// From the verification of #467's fix round. A cleanup that closes a branch before the resolution naming it applies
/// here leaves the Hide intent to that resolution: neither a conflicting side offered again nor a local change
/// publishing nothing fulfils it meanwhile (Fable R1-1, R1-2). Rename and Keep Both of a held resolution close what it
/// decides, as its apply would (Astra R1-1, Fable R2-1). Synthetic values only.
extension SyncConflictTests {
    /// Fable R1-1, R1-2: B's Hidden side and this Mac's Hidden branch, then B's Ask resolution naming the branch's
    /// older digest and its cleanup, in separate fetches. With the cleanup first, B's side offered again applies and
    /// fulfils nothing; neither a Hide chosen again nor an unhide then a Hide does either. The resolution applies under
    /// the intent, Hidden is published over it, and that version's confirmation fulfils it. The resolution first ends
    /// the same.
    func testACleanupBeforeItsResolutionKeepsTheHideThroughTheSideOfferedAgainAndLocalChanges() async throws {
        let changes: [[CredentialPermission]] = [[], [.hidden], [.ask, .hidden]]
        for (index, change) in changes.enumerated() {
            for cleanupFirst in [true, false] {
                let label = "case \(index), cleanup first: \(cleanupFirst)"
                let (library, macs) = try await makeMember()
                let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-AWAITED-\(index)",
                                                                        theirs: .hidden)
                let item = remote.version.itemID
                try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
                XCTAssertEqual(try send(library, macs).first?.itemID, branch.itemID, label)
                let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch,
                                                                 value: "synthetic-resolved")
                if cleanupFirst {
                    XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch], label)
                    XCTAssertEqual(try record(library, item)?.payload.applied?.version().digest, other.version.digest,
                                   "\(label): B's Hidden side, offered again")
                } else {
                    XCTAssertEqual(try receive(library, macs, resolution), [.conflict], label)
                    XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch], label)
                }
                XCTAssertNotNil(try record(library, item)?.payload.awaitedResolution, label)
                for permission in change {
                    try library.vault.updateCredentialPermission(id: id, permission: permission, using: .allow)
                }
                XCTAssertTrue(try library.state(id).hasHideIntent, "\(label): left for the resolution")
                if cleanupFirst { XCTAssertEqual(try receive(library, macs, resolution), [.applied], label) }
                XCTAssertEqual(try value(library, id), "synthetic-resolved", label)
                XCTAssertEqual(try library.row(id), .hidden, label)
                XCTAssertEqual(try library.vault.syncConflicts(), [], label)
                let hidden = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, label)
                XCTAssertEqual(try object(hidden.content).permission, .hidden, "\(label): Hidden published over it")
                try confirm(library, [hidden])
                XCTAssertFalse(try library.state(id).hasHideIntent, "\(label): fulfilled once confirmed")
                XCTAssertNil(try record(library, item)?.payload.awaitedResolution, label)
            }
        }
    }

    /// Fable R1-2: a successor of B's resolution that dominates this Mac's branch, carrying Hidden, applies after the
    /// cleanup and fulfils the intent.
    func testADominatingSuccessorAfterTheCleanupFulfilsTheHideIntent() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-AWAITED-SUCCESSOR", theirs: .hidden)
        let item = remote.version.itemID
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try send(library, macs).first)
        let (_, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-resolved")
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertTrue(try library.state(id).hasHideIntent)
        let successor = try macs.item("B", item, ["B": 5, "Here": hidden.vector.counter(for: try here(macs))],
                                      content: Macs.credential("SYNTHETIC-AWAITED-SUCCESSOR", value: "synthetic-later",
                                                               permission: .hidden))
        XCTAssertEqual(try receive(library, macs, successor), [.applied])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
        XCTAssertFalse(try library.state(id).hasHideIntent, "fulfilled at the successor's apply")
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden))
    }

    /// Two branches closed by their cleanups before either resolution applied here: the original keeps both, so a
    /// version that dominates only the later one leaves the Hide intent waiting, and one that dominates both fulfils it.
    func testTwoCleanupsBeforeTheirResolutionsLeaveTheHideIntentUntilBothAreDecided() async throws {
        let (library, macs) = try await makeMember()
        let name = "SYNTHETIC-TWO-CLEANUPS"
        let (remote, id) = try remoteCredential(library, macs, name)
        let item = remote.version.itemID
        let first = try macs.item("A", Macs.id("first cleaned branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                  content: Macs.credential(name, value: "synthetic-a"))
        let second = try macs.item("B", Macs.id("second cleaned branch"), ["B": 2], kind: .branch, origin: item,
                                   content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, first, second), [.conflict, .conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try XCTUnwrap(try send(library, macs).first { $0.itemID == item })
        let here = restriction.vector.counter(for: try self.here(macs))
        for (branch, counter) in [(first, UInt64(3)), (second, UInt64(4))] {
            XCTAssertEqual(try receive(library, macs, try macs.item(
                "A", branch.version.itemID, ["A": counter, "B": 2, "Here": here], kind: .branch, origin: item,
                resolves: [restriction.digest, branch.version.digest], content: nil)), [.closedBranch])
        }
        XCTAssertTrue(try library.state(id).hasHideIntent)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 5, "Here": here], content: Macs.credential(
            name, value: "synthetic-partial", permission: .hidden))), [.applied])
        XCTAssertTrue(try library.state(id).hasHideIntent, "A's branch still waits for what decides it")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 5, "B": 5, "Here": here],
                                                               content: Macs.credential(name, value: "synthetic-full",
                                                                                        permission: .hidden))), [.applied])
        XCTAssertFalse(try library.state(id).hasHideIntent, "both are decided")
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
    }

    /// Astra R1-1: A's resolution of B's recycled branch takes a name held here, so it is held as a collision. Rename
    /// and Keep Both apply it as an arrival would: the branch it names closes with no cleanup delivered, so the row is
    /// not recycled, nothing is listed, and the version published is the resolution's content.
    func testACollisionChoiceClosesTheBranchItsResolutionNames() async throws {
        for choice in [SyncCollisionChoice.rename("SYNTHETIC-NAMED-RENAMED"), .keepBoth] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("named branch \(choice)")
            let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-NAMED"))
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            let id = try credentialID(library, item)
            let branch = try macs.item("B", Macs.id("recycled branch \(choice)"), ["A": 1, "B": 1], kind: .branch,
                                       origin: item, content: Macs.credential(
                                           "SYNTHETIC-NAMED", value: "synthetic-b",
                                           deletedAt: Date(timeIntervalSince1970: 1_800_000_200)))
            XCTAssertEqual(try receive(library, macs, branch), [.conflict])
            XCTAssertNotNil(try stored(library, id).deletedAt)
            try library.create("SYNTHETIC-NAMED-TAKEN", .ask)
            let resolution = try macs.item("A", item, ["A": 2, "B": 1], resolves: [first.version.digest, branch.version.digest],
                                           content: Macs.credential("SYNTHETIC-NAMED-TAKEN", value: "synthetic-kept"))
            XCTAssertEqual(try receive(library, macs, resolution), [.collision])
            try library.vault.resolveSyncCollision(itemID: item, digest: resolution.version.digest, choice: choice,
                                                   renameSuffix: { "(from A \($0))" }, using: .allow)
            XCTAssertEqual(try record(library, branch.version.itemID)?.payload.closed, true, "\(choice)")
            XCTAssertNil(try stored(library, id).deletedAt, "\(choice): not recycled")
            XCTAssertEqual(try library.vault.syncConflicts(), [], "\(choice)")
            XCTAssertEqual(try library.state(id).reasons, [], "\(choice)")
            let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "\(choice)")
            XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-kept"), "\(choice)")
            XCTAssertNil(try object(published.content).deletedAt, "\(choice)")
        }
    }

    /// Fable R2-1: B's resolution of this Mac's branch takes a name held here, so it is held as a collision, and B's
    /// side stays stored. With its cleanup first, B's side offered again is superseded by the held resolution. Rename
    /// and Keep Both close B's side, which the resolution decided, and without the cleanup the branch it names too, so
    /// nothing is listed and the choice publishes.
    func testACollisionChoiceClosesTheConflictItsResolutionDecided() async throws {
        let choices = [SyncCollisionChoice.rename("SYNTHETIC-DECIDED-RENAMED"), .keepBoth]
        for (index, test) in choices.flatMap({ choice in [true, false].map { (choice, $0) } }).enumerated() {
            let label = "case \(index): \(test.0), cleanup first: \(test.1)"
            let (library, macs) = try await makeMember()
            let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-DECIDED-\(index)")
            let item = remote.version.itemID, taken = "SYNTHETIC-DECIDED-TAKEN-\(index)"
            try library.create(taken, .ask)
            let here = branch.vector.counter(for: try self.here(macs))
            let resolves = [other.version.digest, branch.digest]
            let resolution = try macs.item("B", item, ["B": 3, "Here": here], resolves: resolves,
                                           content: Macs.credential(taken, value: "synthetic-resolved"))
            let cleanup = try macs.item("B", branch.itemID, ["B": 4, "Here": here], kind: .branch, origin: item,
                                        resolves: resolves, content: nil)
            XCTAssertEqual(try receive(library, macs, resolution), [.collision], label)
            if test.1 { XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch], label) }
            try library.vault.resolveSyncCollision(itemID: item, digest: resolution.version.digest, choice: test.0,
                                                   renameSuffix: { "(from B \($0))" }, using: .allow)
            XCTAssertNil(try record(library, item)?.payload.conflicts, label)
            XCTAssertNil(try record(library, item)?.payload.ownBranch, label)
            XCTAssertEqual(try record(library, branch.itemID)?.payload.closed, true, label)
            XCTAssertEqual(try library.vault.syncConflicts(), [], label)
            XCTAssertEqual(try library.state(id).reasons, [], label)
            let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "\(label): it publishes")
            XCTAssertEqual(try object(published.content).components.first?.value, .text("synthetic-resolved"), label)
        }
    }
}
