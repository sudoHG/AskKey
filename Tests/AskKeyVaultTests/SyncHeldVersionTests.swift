import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Holds (credential-sync spec → Receiving, step 2; Holds): withdrawal, Keep and Discard for credentials, groups
/// and branches, covering vectors, covered holds in either order, replay, and the waiting state of a send. A
/// member library ("Here") with A and B; B is the Mac removed. Synthetic values only.
final class SyncHeldVersionTests: SyncConflictTestCase {
    // MARK: Several checked changes

    func testOneAuthenticationChecksEveryOpenHoldBeforeWriting() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        for name in ["SYNTHETIC-ONE", "SYNTHETIC-TWO", "SYNTHETIC-THREE"] {
            _ = try remoteCredential(library, macs, name)
        }
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let shown = try vault.syncHolds().elements
        XCTAssertEqual(shown.count, 3)
        let before = try storedRows(library)
        assertRefused(try decide(library, shown, .keep, using: .deny), "denied", as: .managementAuthenticationRequired)
        XCTAssertEqual(try storedRows(library), before)

        let last = try XCTUnwrap(shown.last?.credentialID)
        try vault.updateCredentialPermission(id: last, permission: .hidden, using: .allow)
        let changed = try storedRows(library)
        XCTAssertThrowsError(try decide(library, shown, .discard)) { XCTAssertEqual($0 as? SyncResolutionError, .changed) }
        XCTAssertEqual(try storedRows(library), changed, "even the first hold is untouched")

        let current = try vault.syncHolds().elements
        try decide(library, try XCTUnwrap(current.first), .discard)
        let reasons = AuthenticationReasons()
        try decide(library, current, .discard, using: .init { reasons.append($0); return true })
        XCTAssertEqual(reasons.values, [SyncResolutionCopy.resolveReason])
        XCTAssertEqual(try vault.syncHolds(), [])
        XCTAssertEqual(try intents(library).count, 3)
        XCTAssertThrowsError(try decide(library, current, .discard)) { XCTAssertEqual($0 as? SyncResolutionError, .notOpen) }
    }

    func testKeepOrdersWithdrawnAndOlderVersionsAndClosesOnlyTheCheckedReplayAsCovered() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("ordered")
        func version(_ counter: UInt64) throws -> SyncInboundItem {
            try macs.item("B", item, ["B": counter], content: Macs.credential("SYNTHETIC-ORDER", value: "synthetic-\(counter)"))
        }
        let withdrawn = try version(3), older = try version(4), latest = try version(5)
        let replay = try version(1), unchecked = try version(2)
        XCTAssertEqual(try receive(library, macs, withdrawn), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try receive(library, macs, latest, replay, older, unchecked), [.held, .held, .held, .held])
        let shown = try library.vault.syncHolds()
        XCTAssertEqual(shown.map(\.digest), [withdrawn, replay, unchecked, older, latest].map(\.version.digest))
        let checked = shown.reversed().filter { $0.digest != unchecked.version.digest }
        try decide(library, checked, .keep)
        XCTAssertEqual(try onlyHold(library).digest, unchecked.version.digest)
        XCTAssertEqual(try library.state(id).holds, [unchecked.version.digest.rawValue])
        let rows = try library.store.readSyncTables { try $0.heldRows(on: item) }
        let covered = try XCTUnwrap(rows.first { try $0.version.digest == replay.version.digest })
        XCTAssertEqual(covered.arrival.decision, .covered)
        XCTAssertEqual(covered.arrival.covering?.digest, withdrawn.version.digest.rawValue)
        XCTAssertEqual(rows.count { $0.arrival.decision == .keep }, 3)
        XCTAssertEqual(try value(library, id), "synthetic-5")
        XCTAssertEqual(try object(intent(library, credential: id).revision).components.first?.value, .text("synthetic-5"))
        try decide(library, try onlyHold(library), .discard)
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item])
        try assertFresh(try XCTUnwrap(built.first), over: [latest.version.vector], macs)
    }

    func testConcurrentHoldsUseDigestOrderAndTheLastKeepStays() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("concurrent")
        try await macs.remove("B", by: "A")
        let one = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-ONE"))
        let two = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-TWO"))
        XCTAssertEqual(try receive(library, macs, one, two), [.held, .held])
        let shown = try library.vault.syncHolds()
        XCTAssertEqual(shown.map(\.digest), [one.version.digest, two.version.digest].sorted())
        try decide(library, shown.reversed(), .keep)
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item])
        XCTAssertEqual(try object(built.first?.content).name, shown.last?.name)
        try assertFresh(try XCTUnwrap(built.first), over: [one.version.vector, two.version.vector], macs)
    }

    func testATakenNameAndWaitingOrChangedBranchesLeaveTheOtherDecisionsStanding() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("origin")
        let origin = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-ORIGIN"))
        XCTAssertEqual(try receive(library, macs, origin), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let taken = try macs.item("B", Macs.id("taken"), ["B": 1], content: Macs.credential("SYNTHETIC-ORIGIN"))
        let change = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-kept"))
        let branch = try macs.item("B", Macs.id("branch"), ["B": 3], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-branch"))
        let waiting = try macs.item("B", Macs.id("waiting"), ["B": 4], kind: .branch, origin: Macs.id("absent"),
                                    content: Macs.credential("SYNTHETIC-WAITING"))
        let other = try macs.item("B", Macs.id("other"), ["B": 5], content: Macs.credential("SYNTHETIC-OTHER"))
        XCTAssertEqual(try receive(library, macs, taken, change, branch, waiting, other), [.held, .held, .held, .held, .held])
        let shown = try library.vault.syncHolds()
        let selected = try [taken, waiting, branch, change, other].map { item in
            try XCTUnwrap(shown.first { $0.digest == item.version.digest })
        }
        XCTAssertTrue(selected[2].isReady, "the branch could be decided on its own")
        assertRefused(try decide(library, selected, .keep), "name", as: .credentialNameConflict("SYNTHETIC-ORIGIN"))
        let left = try library.vault.syncHolds()
        XCTAssertEqual(Set(left.map(\.digest)), Set([taken, branch, waiting].map(\.version.digest)))
        XCTAssertEqual(left.first { $0.itemID == waiting.version.itemID }?.waitsFor, .original)
        XCTAssertEqual(try value(library, id), "synthetic-kept")
        XCTAssertEqual(Set(try intents(library).map { try $0.item }), [item, other.version.itemID])
    }

    func testATakenNameBetweenKeepsRollsBackOnlyItsOwnDecision() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("renamed")
        let holder = try library.create("SYNTHETIC-TAKEN", .ask)
        try await macs.remove("B", by: "A")
        let first = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-FIRST"))
        let taken = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-TAKEN"))
        let last = try macs.item("B", item, ["B": 3], content: Macs.credential("SYNTHETIC-LAST"))
        XCTAssertEqual(try receive(library, macs, first, taken, last), [.held, .held, .held])
        let shown = try library.vault.syncHolds().elements
        assertRefused(try decide(library, shown, .keep), "name", as: .credentialNameConflict("SYNTHETIC-TAKEN"))
        let id = try credentialID(library, item)
        XCTAssertNotEqual(id, holder)
        XCTAssertEqual(try onlyHold(library).digest, taken.version.digest)
        XCTAssertEqual(try library.state(id).holds, [taken.version.digest.rawValue])
        XCTAssertEqual(try object(intent(library, credential: id).revision).name, "SYNTHETIC-LAST")
    }

    func testAnotherWriteBetweenKeepsOnTheSameCredentialLeavesThatHoldOpen() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("changed"), vault = library.vault
        let original = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-CHANGED"))
        XCTAssertEqual(try receive(library, macs, original), [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let first = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-CHANGED", value: "synthetic-first"))
        let next = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-CHANGED", value: "synthetic-next"))
        let other = try macs.item("B", Macs.id("other"), ["B": 3], content: Macs.credential("SYNTHETIC-OTHER"))
        XCTAssertEqual(try receive(library, macs, first, next, other), [.held, .held, .held])
        let shown = try vault.syncHolds()
        vault.onSyncChange {
            vault.onSyncChange {}
            do { try library.applyRemote(id, .hidden, allowRemote: true) } catch { XCTFail("\(error)") }
        }
        defer { vault.onSyncChange {} }
        try decide(library, shown.filter { $0.itemID == item } + shown.filter { $0.itemID != item }, .keep)
        XCTAssertEqual(try onlyHold(library).digest, next.version.digest)
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try value(library, id), "synthetic-first")
        XCTAssertEqual(Set(try intents(library).map { try $0.item }), [item, other.version.itemID])
    }

    func testEndingTheSessionAfterOneCommitStopsTheRemainingDecisions() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        try await macs.remove("B", by: "A")
        for name in ["SYNTHETIC-ONE", "SYNTHETIC-TWO", "SYNTHETIC-THREE"] {
            let item = try macs.item("B", Macs.id(name), ["B": 1], content: Macs.credential(name))
            XCTAssertEqual(try receive(library, macs, item), [.held])
        }
        let shown = try vault.syncHolds().elements
        vault.onSyncChange { [weak vault] in vault?.endManagementSession() }
        assertRefused(try decide(library, shown, .keep), "session ended", as: .managementAuthenticationRequired)
        XCTAssertEqual(try vault.syncHolds().elements, Array(shown.dropFirst()))
        XCTAssertEqual(try intents(library).map { try $0.item }, [try XCTUnwrap(shown.first).itemID])
    }

    // MARK: Withdrawal, Keep and Discard

    func testAWithdrawnCredentialIsHiddenUntilKeptAndItsKeptVersionCoversTheHeldOne() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("withdrawn")
        let first = try macs.item("A", item, ["A": 4], content: Macs.credential("SYNTHETIC-WITHDRAWN", value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 4, "B": 3], content: Macs.credential(
            "SYNTHETIC-WITHDRAWN", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, first, removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")

        XCTAssertEqual(try withdraw(library, macs), [removed.version.digest])
        XCTAssertEqual(try withdraw(library, macs), [removed.version.digest], "replayed, it changes nothing")
        XCTAssertEqual(try library.row(id), .hidden, "withdrawn")
        XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn])
        XCTAssertEqual(try library.state(id).holds, [removed.version.digest.rawValue])
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.credentialID, id)
        XCTAssertTrue(hold.isWithdrawn)
        XCTAssertEqual(hold.choices, [.keep, .discard])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs), [], "only Keep re-signs withdrawn content")

        XCTAssertThrowsError(try decide(library, hold, .keep)) { XCTAssertEqual($0 as? SyncResolutionError, .changed) }
        let shown = try onlyHold(library)
        XCTAssertThrowsError(try decide(library, shown, .keep, using: .deny))
        try decide(library, shown, .keep)
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.state(id).reasons, [])
        XCTAssertEqual(try library.state(id).holds, [])
        XCTAssertEqual(try value(library, id), "synthetic-b")
        XCTAssertThrowsError(try decide(library, hold, .discard)) { XCTAssertEqual($0 as? SyncResolutionError, .notOpen) }
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1)
        try assertFresh(built[0], over: [removed.version.vector, first.version.vector], macs)
        XCTAssertEqual(try object(built[0].content).components.first?.value, .text("synthetic-b"))
        XCTAssertEqual(try object(built[0].content).permission, .hidden, "the outstanding Hide")

        // Another member holds the removed Mac's version until the kept one, which covers it, arrives.
        let other = try secondMac(library)
        XCTAssertEqual(try receive(on: other, macs, first, removed), [.applied, .held])
        XCTAssertEqual(try other.vault.syncHolds().count, 1)
        XCTAssertEqual(try receive(on: other, macs, arrival(built[0])), [.applied])
        XCTAssertEqual(try other.vault.syncHolds(), [], "covered")
        XCTAssertEqual(try receive(on: other, macs, removed), [.ignored])
    }

    func testDiscardingAWithdrawnCredentialReturnsToItsFallbackOrToTheRecycleBin() async throws {
        let (library, macs) = try await makeMember()
        let kept = Macs.id("fallback"), created = Macs.id("created")
        let first = try macs.item("A", kept, ["A": 4], content: Macs.credential("SYNTHETIC-FALLBACK", value: "synthetic-a"))
        let edit = try macs.item("B", kept, ["A": 4, "B": 2], content: Macs.credential(
            "SYNTHETIC-FALLBACK", value: "synthetic-b", permission: .hidden))
        let new = try macs.item("B", created, ["B": 5], content: Macs.credential("SYNTHETIC-CREATED"))
        XCTAssertEqual(try receive(library, macs, first, edit, new), [.applied, .applied, .applied])
        let keptID = try credentialID(library, kept), createdID = try credentialID(library, created)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(Set(try withdraw(library, macs)), [edit.version.digest, new.version.digest])

        for hold in try library.vault.syncHolds() { try decide(library, hold, .discard) }
        XCTAssertEqual(try value(library, keptID), "synthetic-a", "back to its fallback")
        XCTAssertEqual(try library.row(keptID), .ask)
        XCTAssertNil(try stored(library, keptID).deletedAt)
        XCTAssertNotNil(try stored(library, createdID).deletedAt, "with no eligible version, the Recycle Bin")
        XCTAssertEqual(try library.state(createdID).reasons, [])
        let built = try build(library, macs)
        let fallback = try XCTUnwrap(built.first { $0.itemID == kept })
        try assertFresh(fallback, over: [edit.version.vector, first.version.vector], macs)
        XCTAssertEqual(try object(fallback.content).components.first?.value, .text("synthetic-a"))
        let tombstone = try XCTUnwrap(built.first { $0.itemID == created })
        XCTAssertEqual(tombstone.meaning, .deletion)
        try assertFresh(tombstone, over: [new.version.vector], macs)
        XCTAssertEqual(try receive(library, macs, edit, new), [.ignored, .ignored], "decided once")
    }

    /// A send that meets a held record waits; with a waiting send, Keep turns the waiting change into a branch,
    /// built after the kept version so the two stay concurrent, and every member shows the conflict.
    func testKeepTurnsAWaitingChangeIntoABranchConcurrentWithTheKeptVersion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("waiting")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-WAITING", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-WAITING", value: "synthetic-here"),
                                                   using: .allow)
        let held = try macs.item("B", item, ["A": 2, "B": 4], content: Macs.credential("SYNTHETIC-WAITING", value: "synthetic-b"))
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, held), [.held])
        let hold = try onlyHold(library)
        XCTAssertTrue(hold.hasWaitingSend)
        XCTAssertFalse(hold.isWithdrawn)
        XCTAssertEqual(try build(library, macs), [], "the pending change waits on the hold")

        try decide(library, hold, .keep)
        XCTAssertEqual(try value(library, id), "synthetic-b")
        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 2, "the Keep and its branch plan survive a restart")
        let kept = try XCTUnwrap(built.first { $0.itemID == item })
        let branch = try XCTUnwrap(built.first { $0.kind == .branch })
        try assertFresh(kept, over: [held.version.vector, first.version.vector], macs)
        XCTAssertEqual(branch.originID, item)
        XCTAssertEqual(branch.vector.compare(kept.vector), .concurrent)
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-here"))
        let conflict = try self.conflict(library)
        XCTAssertEqual(conflict.source, branch.itemID.rawValue)
        XCTAssertTrue(conflict.isReady)
        try confirm(library, built)

        let other = try secondMac(library)
        XCTAssertEqual(try receive(on: other, macs, first, held, arrival(kept), arrival(branch)),
                       [.applied, .held, .applied, .conflict])
        XCTAssertEqual(try other.vault.syncHolds(), [])
        XCTAssertEqual(try other.vault.syncConflicts().count, 1)

        try resolve(library, conflict, .keepTheOthers)
        XCTAssertEqual(try value(library, id), "synthetic-here")
    }

    /// A pending change waits on the hold: a conflict on the original builds no branch until the hold is
    /// decided, so withdrawn content never reaches a branch. After Discard, a Hide made meanwhile carries the
    /// fallback's content onto the branch.
    func testAPendingChangeMeetingAConflictWaitsForTheHold() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("conflicted")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-CONFLICTED", value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-CONFLICTED", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, first, removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let concurrent = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-CONFLICTED", value: "synthetic-x"))
        XCTAssertEqual(try receive(library, macs, concurrent), [.conflict])
        XCTAssertEqual(try build(library, macs), [], "no branch while the hold is undecided")
        XCTAssertFalse(try conflict(library).isReady)
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.choices, [.discard], "Keep would make a second branch")

        try decide(library, hold, .discard)
        XCTAssertEqual(try value(library, id), "synthetic-a", "a Hide is no change of content")
        let built = try build(library, macs)
        let branch = try XCTUnwrap(built.first { $0.kind == .branch })
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-a"))
        XCTAssertEqual(try object(branch.content).permission, .hidden)
        try assertFresh(branch, over: [removed.version.vector], macs)
        XCTAssertEqual(branch.vector.compare(concurrent.version.vector), .concurrent)
    }

    func testDiscardPublishesTheWaitingSendOnACoveringVector() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("rebased")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-REBASED", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-REBASED", value: "synthetic-here"),
                                                   using: .allow)
        let built = try build(library, macs)
        let held = try macs.item("B", item, ["A": 2, "B": 6], content: Macs.credential("SYNTHETIC-REBASED", value: "synthetic-b"))
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, held), [.held])
        XCTAssertTrue(try library.vault.waitSyncSend(itemID: item, digest: built[0].digest,
                                                     on: .held(digest: held.version.digest.rawValue)))
        XCTAssertEqual(try library.vault.syncSendsDue(), [], "the send waits with the hold")

        try decide(library, try onlyHold(library), .discard)
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [], "the waiting send is taken over")
        let rebased = try build(library, macs)
        XCTAssertEqual(rebased.count, 1)
        try assertFresh(rebased[0], over: [held.version.vector, built[0].vector], macs)
        XCTAssertEqual(try object(rebased[0].content).components.first?.value, .text("synthetic-here"))
        XCTAssertEqual(try value(library, id), "synthetic-here")
    }

    // MARK: Covered holds

    func testAnEligibleVersionThatDominatesAHeldOneClosesItInEitherOrder() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("covered"), later = Macs.id("covered later")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-COVERED", value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-COVERED", value: "synthetic-b"))
        let laterFirst = try macs.item("A", later, ["A": 1], content: Macs.credential("SYNTHETIC-LATER"))
        let laterHeld = try macs.item("B", later, ["A": 1, "B": 1], content: Macs.credential("SYNTHETIC-LATER", value: "b"))
        XCTAssertEqual(try receive(library, macs, first, removed, laterFirst), [.applied, .applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try withdraw(library, macs), [removed.version.digest])
        XCTAssertFalse(try library.vault.waitSyncSend(itemID: item, digest: removed.version.digest,
                                                      on: .held(digest: removed.version.digest.rawValue)),
                       "only a version built here waits")

        // Held first, then the covering version.
        let covering = try macs.item("A", item, ["A": 2, "B": 1], content: Macs.credential("SYNTHETIC-COVERED", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.state(id).reasons, [], "withdrawn lifts")
        XCTAssertEqual(try value(library, id), "synthetic-c")
        XCTAssertEqual(try receive(library, macs, removed), [.ignored])

        // The covering version first, then the held one: covered, never held.
        let laterCovering = try macs.item("A", later, ["A": 2, "B": 1], content: Macs.credential("SYNTHETIC-LATER", value: "c"))
        XCTAssertEqual(try receive(library, macs, laterCovering, laterHeld), [.applied, .ignored])
        XCTAssertEqual(try library.vault.syncHeldDigests(), [removed.version.digest])
    }

    // MARK: Groups and branches

    func testAGroupHoldHasNoPromptAndItsDiscardIsAutomatic() async throws {
        let (library, macs) = try await makeMember()
        let known = Macs.id("known group"), unknown = Macs.id("unknown group")
        let first = try group(macs, "A", known, ["A": 3], "SYNTHETIC-KNOWN")
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let renamed = try group(macs, "B", known, ["A": 2, "B": 2], "SYNTHETIC-RENAMED")
        let created = try group(macs, "B", unknown, ["B": 5], "SYNTHETIC-UNKNOWN")
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, renamed, created), [.held, .held])
        XCTAssertEqual(try library.vault.syncHolds(), [], "no prompt")
        XCTAssertEqual(try build(library, macs, frozen: true), [], "a freeze holds it")

        let built = try build(library, macs)
        XCTAssertEqual(built.count, 2)
        let own = try XCTUnwrap(built.first { $0.itemID == known })
        XCTAssertEqual(try groupObject(own.content).name, "SYNTHETIC-KNOWN")
        XCTAssertTrue(try groupObject(own.content).present)
        try assertFresh(own, over: [renamed.version.vector, first.version.vector], macs)
        let absent = try XCTUnwrap(built.first { $0.itemID == unknown })
        XCTAssertEqual(try groupObject(absent.content).name, "SYNTHETIC-UNKNOWN")
        XCTAssertFalse(try groupObject(absent.content).present)
        try assertFresh(absent, over: [created.version.vector], macs)
        XCTAssertEqual(try build(library, macs), [], "decided once")
        try confirm(library, built)
        XCTAssertEqual(try receive(library, macs, renamed, created), [.ignored, .ignored])
    }

    /// #455 Fable R2-1: a held branch whose original is not here is held, not awaiting its origin; it is not ready
    /// until the original arrives, whose credential then carries the hold.
    func testAHeldBranchWaitsForItsOriginalThenResolvesAsTheChoiceMaps() async throws {
        let (library, macs) = try await makeMember()
        let kept = Macs.id("kept origin"), dropped = Macs.id("dropped origin")
        let keptBranch = Macs.id("kept branch"), droppedBranch = Macs.id("dropped branch")
        let keptHeld = try macs.item("B", keptBranch, ["B": 4], kind: .branch, origin: kept,
                                     content: Macs.credential("SYNTHETIC-KEPT", value: "synthetic-b"))
        let droppedHeld = try macs.item("B", droppedBranch, ["B": 6], kind: .branch, origin: dropped,
                                        content: Macs.credential("SYNTHETIC-DROPPED", value: "synthetic-b"))
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, keptHeld, droppedHeld), [.held, .held])
        let waiting = try library.vault.syncHolds()
        XCTAssertEqual(waiting.map(\.waitsFor), [.original, .original])
        try decide(library, try XCTUnwrap(waiting.first), .keep)
        XCTAssertEqual(try library.vault.syncHolds(), waiting)

        let keptOrigin = try macs.item("A", kept, ["A": 3], content: Macs.credential("SYNTHETIC-KEPT", value: "synthetic-a"))
        let droppedOrigin = try macs.item("A", dropped, ["A": 2], content: Macs.credential("SYNTHETIC-DROPPED", value: "a"))
        XCTAssertEqual(try receive(library, macs, keptOrigin, droppedOrigin), [.applied, .applied])
        let keptID = try credentialID(library, kept)
        XCTAssertEqual(try library.state(keptID).holds, [keptHeld.version.digest.rawValue], "the hold attaches at binding")
        let holds = try library.vault.syncHolds()
        XCTAssertEqual(holds.map(\.isReady), [true, true])
        try decide(library, try XCTUnwrap(holds.first { $0.itemID == keptBranch }), .keep)
        try decide(library, try XCTUnwrap(holds.first { $0.itemID == droppedBranch }), .discard)
        XCTAssertEqual(try value(library, keptID), "synthetic-b", "Keep resolves as Keep the Other's")
        XCTAssertEqual(try value(library, try credentialID(library, dropped)), "a", "Discard as Keep This Mac's")
        XCTAssertEqual(try library.state(keptID).holds, [])

        let built = try build(library, macs)
        let keptResolution = try XCTUnwrap(built.first { $0.itemID == kept })
        XCTAssertEqual(Set(keptResolution.resolves), [keptOrigin.version.digest, keptHeld.version.digest])
        try assertFresh(keptResolution, over: [keptOrigin.version.vector, keptHeld.version.vector], macs)
        let droppedResolution = try XCTUnwrap(built.first { $0.itemID == dropped })
        try assertFresh(droppedResolution, over: [droppedOrigin.version.vector, droppedHeld.version.vector], macs)
        XCTAssertEqual(try object(droppedResolution.content).components.first?.value, .text("a"))

        // Astra R1-6: once a resolution is confirmed, its plan publishes the held branch's cleanup, after a restart.
        try confirm(library, built)
        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
        let cleanups = try build(library, macs)
        XCTAssertEqual(Set(cleanups.map(\.itemID)), [keptBranch, droppedBranch])
        for cleanup in cleanups { XCTAssertEqual(cleanup.meaning, .cleanup) }
        let keptCleanup = try XCTUnwrap(cleanups.first { $0.itemID == keptBranch })
        XCTAssertEqual(Set(keptCleanup.resolves), Set(keptResolution.resolves))
        try assertFresh(keptCleanup, over: [keptHeld.version.vector, keptResolution.vector], macs)
        let droppedCleanup = try XCTUnwrap(cleanups.first { $0.itemID == droppedBranch })
        try assertFresh(droppedCleanup, over: [droppedHeld.version.vector, droppedResolution.vector], macs)
    }

    // MARK: Helpers

    /// Withdraws what the chain view after the latest statement no longer makes eligible.
    @discardableResult
    func withdraw(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncDigest] {
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(),
                                                                     here: "Here"))
    }

    func onlyHold(_ library: SyncPermissionLibrary, file: StaticString = #filePath,
                          line: UInt = #line) throws -> SyncHold {
        let holds = try library.vault.syncHolds()
        XCTAssertEqual(holds.count, 1, "one open hold", file: file, line: line)
        return try XCTUnwrap(holds.first, file: file, line: line)
    }

    func decide(_ library: SyncPermissionLibrary, _ hold: SyncHold, _ choice: SyncHoldChoice,
                        using authenticator: ManagementAuthenticator = .allow) throws {
        try decide(library, [hold], choice, using: authenticator)
    }

    private func decide(_ library: SyncPermissionLibrary, _ holds: [SyncHold], _ choice: SyncHoldChoice,
                        using authenticator: ManagementAuthenticator = .allow) throws {
        try library.vault.decideSyncHolds(holds, choice: choice,
                                          renameSuffix: { _, number in number == 1 ? "(from B)" : "(from B \(number))" },
                                          using: authenticator)
    }
}
