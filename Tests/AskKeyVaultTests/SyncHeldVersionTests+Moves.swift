import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c items 7 to 11: this Mac's change over a withdrawn version moves onto a covering version when it was built
/// and not confirmed, after a freeze or an interruption, and when the covering side becomes a collision; a branch's
/// withdrawal is covered by its original whatever the order; and Discard of a withdrawn version publishes what its
/// row shows. Synthetic values only.
extension SyncHeldVersionTests {
    /// R4 Astra R1-2 = Fable R1-4: a Hide built over B's version and not confirmed before B's removal is the change it
    /// is. A's covering version applies over it, and the Hide moves onto it, instead of a branch re-signing B's content.
    func testABuiltPermissionChangeOverAWithdrawnVersionMovesOntoACoveringVersion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("built over withdrawn")
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(
            "SYNTHETIC-BUILT-MOVE", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4], content: Macs.credential(
            "SYNTHETIC-BUILT-MOVE", value: "synthetic-a")), removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs).count, 1, "the Hide, built and not confirmed")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-BUILT-MOVE", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try value(library, id), "synthetic-c")
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [], "the built change went back to being the change")
        let moved = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(moved.itemID, item)
        XCTAssertEqual(try object(moved.content).components.first?.value, .text("synthetic-c"))
        XCTAssertEqual(try object(moved.content).permission, .hidden)
        try assertFresh(moved, over: [covering.version.vector], macs)
    }

    /// R4 Fable R1-3 = Astra R1-3: a withdrawal while frozen applies the covering side's restrictions only, so the
    /// move waits. A replayed withdrawal, or the thaw's call, derives it again from stored state.
    func testACoveringMoveAFreezeHeldBackIsDerivedAgainOnReplayOrThaw() async throws {
        for thaw in [false, true] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("frozen move \(thaw)")
            let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(
                "SYNTHETIC-FROZEN-MOVE", value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4], content: Macs.credential(
                "SYNTHETIC-FROZEN-MOVE", value: "synthetic-a")), removed), [.applied, .applied])
            let id = try credentialID(library, item)
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
                "SYNTHETIC-FROZEN-MOVE", value: "synthetic-c"))
            XCTAssertEqual(try receive(library, macs, covering), [.conflict], "against the unsent Hide")
            try await macs.remove("B", by: "A")
            try library.vault.withdrawSyncVersions(context: macs.context(
                frozen: true, excluded: try library.vault.syncHeldDigests(), here: "Here"))
            XCTAssertEqual(try value(library, id), "synthetic-b", "frozen: only restrictions")
            XCTAssertEqual(try library.vault.syncConflicts().count, 1)
            if thaw {
                try library.vault.retrySyncCoveringMoves(context: macs.context(
                    excluded: try library.vault.syncHeldDigests(), here: "Here"))
            } else {
                try withdraw(library, macs)
            }
            XCTAssertEqual(try value(library, id), "synthetic-c", thaw ? "the thaw" : "the replay")
            XCTAssertEqual(try library.vault.syncConflicts(), [])
            let moved = try intent(library, credential: id)
            XCTAssertEqual(moved.base?.digest, covering.version.digest.rawValue)
            XCTAssertEqual(moved.permission, .hidden)
        }
    }

    /// Astra R1-8: B's branch that an eligible version of its original already covers opens no hold at B's removal,
    /// as it would be ignored arriving after it, so both orders end alike.
    func testABranchAnEligibleVersionOfItsOriginalCoversOpensNoHoldInEitherOrder() async throws {
        for departureFirst in [false, true] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("covered branch \(departureFirst)")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                "SYNTHETIC-COVERED-BRANCH"))), [.applied])
            let id = try credentialID(library, item)
            let branch = try macs.item("B", Macs.id("branch \(departureFirst)"), ["A": 1, "B": 1], kind: .branch,
                                       origin: item, content: Macs.credential("SYNTHETIC-COVERED-BRANCH", value: "b"))
            let covering = try macs.item("A", item, ["A": 2, "B": 1], content: Macs.credential(
                "SYNTHETIC-COVERED-BRANCH", value: "a"))
            if departureFirst {
                XCTAssertEqual(try receive(library, macs, covering), [.applied])
                try await macs.remove("B", by: "A")
                try withdraw(library, macs)
                XCTAssertEqual(try receive(library, macs, branch), [.ignored])
            } else {
                XCTAssertEqual(try receive(library, macs, branch, covering), [.conflict, .applied])
                try await macs.remove("B", by: "A")
                try withdraw(library, macs)
            }
            XCTAssertEqual(try library.vault.syncHolds(), [], "covered")
            XCTAssertEqual(try library.vault.syncConflicts(), [])
            XCTAssertEqual(try library.state(id).holds, [])
            XCTAssertEqual(try library.state(id).reasons, [])
        }
    }

    /// R4 Astra R2-2: the covering side the withdrawal offers again meets a name another credential holds. It is held
    /// as a collision and leaves the conflict, so the same arrival is never both.
    func testACoveringSideOfferedAgainThatCollidesLeavesTheConflict() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("move into a collision")
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(
            "SYNTHETIC-MOVE-NAME", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 4], content: Macs.credential(
            "SYNTHETIC-MOVE-NAME", value: "synthetic-a")), removed), [.applied, .applied])
        let id = try credentialID(library, item)
        _ = try library.create("SYNTHETIC-TAKEN-NAME", .ask)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN-NAME", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.conflict])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertNil(try record(library, item)?.payload.conflicts)
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.vault.syncCollisions().map(\.digest), [covering.version.digest])
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [removed.version.digest], "nothing covers it any more")
        XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn, .collision])
    }

    /// R4 Fable R2-1: Discard of C's withdrawn version while an earlier decision's version is not confirmed yet. A
    /// Discard's content, C's then, gives way to the fallback, which the row and the covering version both take; a
    /// Keep's content stays, in the row and in the covering version alike.
    func testDiscardOverAnUnconfirmedDecisionPublishesWhatTheRowShows() async throws {
        for earlier in [SyncHoldChoice.discard, .keep] {
            let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
            let macs = try SyncApplyMacs(libraryID: library.libraryID)
            try await macs.found("A", adding: ["B", "C", "Here"])
            try library.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
            try library.store.writeSyncTables {
                try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded())
            }
            let item = Macs.id("decided then withdrawn \(earlier)")
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
                "SYNTHETIC-DECIDED", value: "synthetic-a")), try macs.item("C", item, ["A": 1, "C": 1],
                                                                            content: Macs.credential(
                                                                                "SYNTHETIC-DECIDED", value: "synthetic-c"))),
                           [.applied, .applied])
            let id = try credentialID(library, item)
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
                "SYNTHETIC-DECIDED", value: "synthetic-b"))), [.held])
            try decide(library, try onlyHold(library), earlier)
            try await macs.remove("C", by: "A")
            try withdraw(library, macs)
            try decide(library, try onlyHold(library), .discard)
            let expected = earlier == .keep ? "synthetic-b" : "synthetic-a"
            XCTAssertEqual(try value(library, id), expected, "the row after \(earlier)")
            let covering = try XCTUnwrap(try build(library, macs).first)
            XCTAssertEqual(try object(covering.content).components.first?.value, .text(expected),
                           "what the covering version publishes after \(earlier)")
        }
    }
}
