import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Conflicts, branches, cleanup tombstones and holds in the apply core (credential-sync spec →
/// Receiving; Conflicts, collisions and holds; Permissions → Under a reason).
final class SyncApplyConflictTests: SyncApplyTestCase {
    private typealias Macs = SyncApplyMacs
    private let item = SyncApplyMacs.id("origin")
    private let branchID = SyncApplyMacs.id("branch")

    func testAConcurrentVersionOpensAConflictWithItsRestrictionsUntilAResolutionDecides() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let mine = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-CONFLICT", permission: .allowed))
        try apply(library, macs, mine)
        let id = try credentialID(library, item)
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        let theirs = try macs.item("C", item, ["C": 1], content: Macs.credential(
            "SYNTHETIC-CONFLICT", value: "theirs", permission: .hidden, expiresAt: expiry))
        XCTAssertEqual(try apply(library, macs, theirs), [.conflict])
        XCTAssertEqual(try library.row(id), .hidden, "the conflicting version's permission caps the row")
        XCTAssertEqual(try library.state(id).base, .allowed, "its resolution decides the base")
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: expiry))
        XCTAssertEqual(try value(library, id), "synthetic-value", "the rest stays as this Mac had it")
        XCTAssertEqual(try library.state(id).localChangeLimit, .choicesAndHide)
        assertRefused(try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow), "edit")
        XCTAssertTrue(try events(library)[0].changes.isSuperset(of: [.conflict, .permission, .expiry]))
        let eventCount = try events(library).count
        XCTAssertEqual(try apply(library, macs, theirs), [.conflict], "already open")
        XCTAssertEqual(try events(library).count, eventCount, "and recorded once")

        // A later version on the same line replaces the open one and its cap.
        let later = try macs.item("C", item, ["C": 2], content: Macs.credential("SYNTHETIC-CONFLICT", permission: .ask))
        XCTAssertEqual(try apply(library, macs, later), [.conflict])
        XCTAssertEqual(try record(library, item)?.payload.conflicts?.map(\.bytes), [later.version.bytes])
        XCTAssertEqual(try library.state(id).reasons.map(\.cap), [.ask])

        let resolution = try macs.item("B", item, ["B": 2, "C": 2], resolves: [mine.version.digest, later.version.digest],
                                       content: Macs.credential("SYNTHETIC-CONFLICT", value: "resolved", permission: .allowed))
        XCTAssertEqual(try apply(library, macs, resolution), [.applied])
        XCTAssertEqual(try library.state(id).reasons, [])
        XCTAssertNil(try record(library, item)?.payload.conflicts)
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-CONFLICT"), .allowed)
        XCTAssertEqual(try value(library, id), "resolved")
    }

    func testABranchIsAConflictOnItsOriginUntilItsCleanupCloses() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let original = try macs.item("B", item, ["B": 1],
                                     content: Macs.credential("SYNTHETIC-ORIGIN", permission: .allowed))
        try apply(library, macs, original)
        let id = try credentialID(library, item)
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ORIGIN", value: "branch", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, branch), [.conflict])
        XCTAssertEqual(try library.boundRecords().map(\.credentialID), [id], "a branch creates no credential")
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: branchID.rawValue, cap: .hidden)])

        let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: item,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try apply(library, macs, cleanup, frozen: true), [.restricted], "lifting waits for the thaw")
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try apply(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try library.state(id).reasons, [])
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-ORIGIN"), .allowed)
        XCTAssertNotNil(try stored(library, id), "a cleanup deletes no credential")
        XCTAssertEqual(try value(library, id), "synthetic-value")
        let later = try macs.item("C", branchID, ["C": 2], kind: .branch, origin: item,
                                  content: Macs.credential("SYNTHETIC-ORIGIN", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, later), [.ignored], "a closed branch takes no later version")
        XCTAssertEqual(try library.row(id), .allowed)
    }

    func testACleanupBeforeItsBranchAndAResolutionNamingTheBranchCloseItToo() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-ORDER", permission: .allowed))
        try apply(library, macs, original)
        let id = try credentialID(library, item)
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ORDER", permission: .hidden))
        let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: item,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try apply(library, macs, cleanup, branch), [.closedBranch, .ignored])
        XCTAssertEqual(try library.row(id), .allowed, "the branch never restricts once closed")

        let other = SyncApplyMacs.id("second origin"), otherBranch = SyncApplyMacs.id("second branch")
        let second = try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-RESOLVED", permission: .allowed))
        let secondBranch = try macs.item("C", otherBranch, ["C": 1], kind: .branch, origin: other,
                                         content: Macs.credential("SYNTHETIC-RESOLVED", permission: .ask))
        try apply(library, macs, second, secondBranch)
        let secondID = try credentialID(library, other)
        XCTAssertEqual(try library.row(secondID), .ask)
        let resolution = try macs.item("B", other, ["B": 2, "C": 1],
                                       resolves: [second.version.digest, secondBranch.version.digest],
                                       content: Macs.credential("SYNTHETIC-RESOLVED", permission: .allowed))
        XCTAssertEqual(try apply(library, macs, resolution), [.applied])
        XCTAssertEqual(try library.state(secondID).reasons, [], "a resolution naming the branch closes it")
        XCTAssertEqual(try record(library, otherBranch)?.payload.closed, true)
        XCTAssertEqual(try apply(library, macs, secondBranch), [.ignored])
    }

    func testABranchWhoseOriginIsNotHereWaitsForIt() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-WAITING"))
        XCTAssertEqual(try apply(library, macs, branch), [.awaitingOrigin])
        XCTAssertNil(try record(library, branchID))
    }

    // MARK: Holds

    func testAVersionFromARemovedMacIsHeldAndOpensAnUndecidedHoldWithoutACap() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-HELD")))
        let id = try credentialID(library, item)
        let held = try macs.item("C", item, ["B": 1, "C": 1],
                                 content: Macs.credential("SYNTHETIC-HELD", value: "removed", permission: .allowed))
        let listedItem = SyncApplyMacs.id("listed")
        let listed = try macs.item("C", listedItem, ["C": 1], content: Macs.credential("SYNTHETIC-LISTED"))
        try await macs.remove("C", by: "A", listing: [listed.version])

        XCTAssertEqual(try apply(library, macs, held, listed), [.held, .applied], "a listed version stays in force")
        XCTAssertEqual(try library.vault.syncHeldDigests(), [held.version.digest])
        XCTAssertEqual(try value(library, id), "synthetic-value")
        let state = try library.state(id)
        XCTAssertEqual(state.holds, [held.version.digest.rawValue])
        XCTAssertEqual(state.reasons, [], "a hold has no cap")
        XCTAssertEqual(try library.row(id), .ask)
        XCTAssertEqual(state.localChangeLimit, .choicesAndHide)
        assertRefused(_ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-HELD", value: "edit"),
                                                                 using: .allow), "an edit while the hold is open")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        var hidden = try library.state(id)
        XCTAssertTrue(hidden.hasHideIntent)
        XCTAssertFalse(hidden.fulfillHideIntent(confirmedCurrent: .hidden), "not while the hold is undecided")
        XCTAssertEqual(try apply(library, macs, held), [.held], "already held, and held once")
        XCTAssertTrue(hidden.closeHold(source: held.version.digest.rawValue))
        XCTAssertTrue(hidden.fulfillHideIntent(confirmedCurrent: .hidden))
    }

    func testAHeldVersionsHoldReadsBackAndAStoredStateWithoutHoldsHasNone() throws {
        let source = Data(repeating: 0xC3, count: 32)
        var state = SyncPermissionState(base: .allowed, synced: .allowed)
        state.openHold(source: source)
        state.openHold(source: source)
        XCTAssertEqual(state.holds, [source])
        XCTAssertEqual(state.effective, .allowed)
        XCTAssertTrue(state.hasOpenDecision)
        let decoded = try SyncRecordPayload(encoded: SyncRecordPayload(permission: state).encoded())
        XCTAssertEqual(decoded.permission, state)

        let earlier = try PropertyListSerialization.data(fromPropertyList: [
            "base": "allowed", "synced": "allowed", "reasons": [] as [Any], "hasHideIntent": false,
        ], format: .binary, options: 0)
        let read = try PropertyListDecoder().decode(SyncPermissionState.self, from: earlier)
        XCTAssertEqual(read, SyncPermissionState(base: .allowed, synced: .allowed))
        XCTAssertEqual(read.localChangeLimit, .none)
    }
}
