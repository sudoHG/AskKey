import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The apply core gives the same result whatever the arrival order and however often a batch
/// is offered again, and a freeze never loosens (credential-sync spec → Receiving; Conflicts,
/// collisions and holds; Freeze and branch choice).
final class SyncApplyOrderTests: SyncApplyTestCase {
    private typealias Macs = SyncApplyMacs

    func testAReplayedOrReorderedConflictLeavesOneOpenConflict() async throws {
        let (library, macs) = try await makeSyncLibrary()
        for (index, reversed) in [false, true].enumerated() {
            let item = Macs.id("replay \(index)"), name = "SYNTHETIC-REPLAY-\(index)"
            try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(name, permission: .allowed)))
            let id = try credentialID(library, item)
            let first = try macs.item("C", item, ["C": 1], content: Macs.credential(name, permission: .hidden))
            let second = try macs.item("C", item, ["C": 2], content: Macs.credential(name, permission: .ask))
            if reversed {
                XCTAssertEqual(try apply(library, macs, second, first), [.conflict, .ignored])
            } else {
                XCTAssertEqual(try apply(library, macs, first, second, first, second),
                               [.conflict, .conflict, .ignored, .conflict])
            }
            let events = try events(library).count
            XCTAssertEqual(try apply(library, macs, first, second), [.ignored, .conflict], "the batch again")
            XCTAssertEqual(try self.events(library).count, events, "replaying records nothing")
            XCTAssertEqual(try record(library, item)?.payload.conflicts?.map(\.bytes), [second.version.bytes])
            XCTAssertEqual(try library.state(id).reasons, [.conflict(source: second.version.digest.rawValue, cap: .ask)])
            XCTAssertEqual(try library.row(id), .ask)
        }
    }

    /// The other side recycled and shortened the credential in its branch; a later version of
    /// the original that names nothing leaves the branch open, so both stay in the row in
    /// either order, until the cleanup closes the branch.
    func testAnOpenConflictsRecycleAndExpiryStayWhateverTheArrivalOrder() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let recycledAt = Date(timeIntervalSince1970: 1_700_000_000), expiry = Date(timeIntervalSince1970: 1_900_000_000)
        var results: [[String?]] = []
        for (index, branchFirst) in [false, true].enumerated() {
            let item = Macs.id("order \(index)"), branchID = Macs.id("order branch \(index)")
            let name = "SYNTHETIC-ORDER-\(index)"
            let original = try macs.item("B", item, ["B": 1], content: Macs.credential(name, permission: .allowed))
            let later = try macs.item("B", item, ["B": 2], content: Macs.credential(name, value: "later", permission: .allowed))
            let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item, content: Macs.credential(
                name, permission: .ask, expiresAt: expiry, deletedAt: recycledAt))
            let outcomes = try apply(library, macs, original, branchFirst ? branch : later, branchFirst ? later : branch)
            XCTAssertEqual(outcomes, branchFirst ? [.applied, .conflict, .applied] : [.applied, .applied, .conflict])
            let id = try credentialID(library, item)
            let row = try stored(library, id)
            let applied = try record(library, item)?.payload.applied?.bytes == later.version.bytes ? "later" : "earlier"
            results.append([row.deletedAt, row.expiresAt, applied])
            XCTAssertEqual(try agent(library, named: name), .unavailable, "still in the Recycle Bin")

            let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: item,
                                        resolves: [original.version.digest, branch.version.digest], content: nil)
            XCTAssertEqual(try apply(library, macs, cleanup), [.closedBranch])
            let closed = try stored(library, id)
            XCTAssertNil(closed.deletedAt, "the closed branch's recycle leaves the row")
            XCTAssertNil(closed.expiresAt)
            XCTAssertNil(try library.store.readSyncTables { try $0.recycleClock(credentialID: id) })
            XCTAssertEqual(try agent(library, named: name), .allowed)
        }
        XCTAssertEqual(results[0], results[1])
        XCTAssertEqual(results[0], [sharedDateFormatter.string(from: recycledAt), sharedDateFormatter.string(from: expiry),
                                    "later"])
    }

    /// A later version of the original that dominates the cleanup's vector does not cover the
    /// cleanup, which is matched against its own branch record first.
    func testACleanupClosesItsBranchAfterALaterOriginalThatDominatesIt() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("precedence"), branchID = Macs.id("precedence branch")
        let original = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-FIRST", permission: .allowed))
        let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-FIRST", permission: .hidden))
        let later = try macs.item("B", item, ["B": 3, "C": 1], content: Macs.credential("SYNTHETIC-FIRST", permission: .allowed))
        let cleanup = try macs.item("B", branchID, ["B": 2, "C": 1], kind: .branch, origin: item,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try apply(library, macs, original, branch, later, cleanup), [.applied, .conflict, .applied, .closedBranch])
        XCTAssertEqual(try library.state(credentialID(library, item)).reasons, [])
    }

    func testAFrozenMacNeverLoosensAnOpenConflictOrBranch() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("frozen conflict")
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-CAP", permission: .allowed)))
        let id = try credentialID(library, item)
        let hidden = try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-CAP", permission: .hidden))
        let allow = try macs.item("C", item, ["C": 2], content: Macs.credential("SYNTHETIC-CAP", permission: .allowed))
        try apply(library, macs, hidden)
        XCTAssertEqual(try apply(library, macs, allow, frozen: true), [.restricted])
        XCTAssertEqual(try library.row(id), .hidden, "the Hidden conflict stays while frozen")
        XCTAssertEqual(try library.state(id).reasons.count, 2)
        XCTAssertEqual(try apply(library, macs, allow, frozen: true), [.restricted], "still held back")
        XCTAssertEqual(try apply(library, macs, allow), [.conflict], "the thaw completes the replacement")
        XCTAssertEqual(try library.state(id).reasons, [.conflict(source: allow.version.digest.rawValue, cap: .allowed)])
        XCTAssertEqual(try record(library, item)?.payload.conflicts?.map(\.bytes), [allow.version.bytes])
        XCTAssertEqual(try library.row(id), .allowed)

        let origin = Macs.id("frozen origin"), branchID = Macs.id("frozen branch")
        try apply(library, macs, try macs.item("B", origin, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-BRANCH-CAP", permission: .allowed)))
        let originID = try credentialID(library, origin)
        let hiddenBranch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: origin,
                                         content: Macs.credential("SYNTHETIC-BRANCH-CAP", permission: .hidden))
        let allowBranch = try macs.item("C", branchID, ["C": 2], kind: .branch, origin: origin,
                                        content: Macs.credential("SYNTHETIC-BRANCH-CAP", permission: .allowed))
        try apply(library, macs, hiddenBranch)
        XCTAssertEqual(try apply(library, macs, allowBranch, frozen: true), [.restricted])
        XCTAssertEqual(try library.row(originID), .hidden)
        XCTAssertEqual(try record(library, branchID)?.payload.applied?.bytes, hiddenBranch.version.bytes)
        XCTAssertEqual(try apply(library, macs, allowBranch), [.conflict])
        XCTAssertEqual(try library.state(originID).reasons, [.conflict(source: branchID.rawValue, cap: .allowed)])
        XCTAssertEqual(try library.row(originID), .allowed)
    }

    /// Holds stored before any credential is bound to their item, a held branch's included,
    /// attach to the credential its original version creates, in either order and on replay.
    func testHoldsStoredBeforeTheirCredentialIsBoundAttachToIt() async throws {
        let (library, macs) = try await makeSyncLibrary()
        var held: [String: [Data]] = [:]
        for (index, originFirst) in [false, true].enumerated() {
            let origin = Macs.id("held origin \(index)"), branchID = Macs.id("held branch \(index)")
            let original = try macs.item("B", origin, ["B": 1], content: Macs.credential("SYNTHETIC-HOLD-\(index)"))
            let branch = try macs.item("C", branchID, ["C": 1], kind: .branch, origin: origin,
                                       content: Macs.credential("SYNTHETIC-HOLD-\(index)", permission: .allowed))
            let version = try macs.item("C", origin, ["C": 1], content: Macs.credential("SYNTHETIC-HOLD-\(index)"))
            held["\(index)"] = [branch.version.digest.rawValue, version.version.digest.rawValue].sorted {
                $0.lexicographicallyPrecedes($1)
            }
            if index == 0 { try await macs.remove("C", by: "A") }
            let outcomes = originFirst ? try apply(library, macs, original, branch, version)
                : try apply(library, macs, branch, version, original)
            XCTAssertEqual(outcomes, originFirst ? [.applied, .held, .held] : [.held, .held, .applied])
            XCTAssertEqual(try apply(library, macs, branch, version), [.held, .held], "replayed")
            let state = try library.state(credentialID(library, origin))
            XCTAssertEqual(state.holds, held["\(index)"], "origin first: \(originFirst)")
            XCTAssertEqual(state.localChangeLimit, .choicesAndHide)
        }
    }
}
