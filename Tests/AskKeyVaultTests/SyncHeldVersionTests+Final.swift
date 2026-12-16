import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the final verification of #464 (Fable and Astra on `9bbdec2`): this Mac's own branch across a
/// hold decision, permissions over withdrawn versions, built changes, kept branches, set-aside sends, Discard's
/// recycle state, withdrawal's moves, refused newer formats and the deletion label.
extension SyncHeldVersionTests {
    /// F R1-2 = A R1-1: the departure moves the other side of this Mac's published branch into a hold. Discard
    /// resolves the branch as Keep This Mac's; Keep leaves it an ordinary conflict against the kept version. Either
    /// way later edits build.
    func testAHoldDecisionTakesThisMacsPublishedBranchWithIt() async throws {
        let (library, macs) = try await makeMember()
        let discarded = Macs.id("own branch discard"), kept = Macs.id("own branch keep")
        var sides: [SyncID: SyncInboundItem] = [:]
        for (item, name) in [(discarded, "SYNTHETIC-OB-DISCARD"), (kept, "SYNTHETIC-OB-KEEP")] {
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(name))),
                           [.applied])
            _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                       .init(name: name, value: "synthetic-here"), using: .allow)
            let side = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, side), [.conflict])
            sides[item] = side
        }
        let branches = try send(library, macs).filter { $0.kind == .branch }
        XCTAssertEqual(branches.count, 2)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == discarded }), .discard)
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == kept }), .keep)
        XCTAssertNil(try record(library, discarded)?.payload.ownBranch)
        XCTAssertNil(try record(library, kept)?.payload.ownBranch)
        XCTAssertEqual(try value(library, credentialID(library, discarded)), "synthetic-here")
        XCTAssertEqual(try value(library, credentialID(library, kept)), "synthetic-b")

        let first = try build(library, macs)
        let resolution = try XCTUnwrap(first.first { $0.itemID == discarded })
        let ownBranch = try XCTUnwrap(branches.first { $0.originID == discarded })
        XCTAssertEqual(Set(resolution.resolves), [try XCTUnwrap(sides[discarded]).version.digest, ownBranch.digest])
        try confirm(library, first)
        let cleanup = try XCTUnwrap(try send(library, macs).first { $0.itemID == ownBranch.itemID })
        XCTAssertEqual(cleanup.meaning, .cleanup)
        let conflict = try self.conflict(library)
        XCTAssertEqual(conflict.itemID, kept, "the kept branch shows as an ordinary conflict")
        XCTAssertTrue(conflict.isReady)
        try resolve(library, conflict, .keepTheOthers)
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.resolution])
        XCTAssertEqual(try send(library, macs).map(\.meaning), [.cleanup], "the released branch closes as any does")
        for item in [discarded, kept] {
            _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                       .init(name: try object(try XCTUnwrap(record(library, item)?.payload
                                                           .applied).version().content).name, value: "synthetic-later"),
                                                       using: .allow)
        }
        let later = try build(library, macs).filter { $0.kind == .credential }
        XCTAssertEqual(Set(later.map(\.itemID)), [discarded, kept], "later edits build")
        for version in later { XCTAssertEqual(try object(version.content).components.first?.value, .text("synthetic-later")) }
    }

    /// F R1-1: with Use Allow from other Macs off, a restore made over a withdrawn Allow version never loosens the
    /// credential, whether a covering version arrives or the person discards it.
    func testAWithdrawnAllowNeverLoosensTheCredential() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let covered = Macs.id("allow covered"), discarded = Macs.id("allow discarded")
        let recycledAt = Date(timeIntervalSince1970: 1_800_000_400)
        for (item, name) in [(covered, "SYNTHETIC-ALLOW-C"), (discarded, "SYNTHETIC-ALLOW-D")] {
            XCTAssertEqual(try receive(library, macs,
                                       try macs.item("A", item, ["A": 3], content: Macs.credential(name, permission: .ask)),
                                       try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                                           name, value: "b", permission: .allowed, deletedAt: recycledAt))),
                           [.applied, .applied])
            try library.vault.restoreRecycledTextCredential(id: try credentialID(library, item), using: .allow)
        }
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", covered, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-ALLOW-C", value: "c", permission: .ask))), [.applied])
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == discarded }), .discard)
        let built = try build(library, macs)
        for item in [covered, discarded] {
            XCTAssertEqual(try library.row(try credentialID(library, item)), .ask)
            XCTAssertEqual(try object(built.first { $0.itemID == item }?.content).permission, .ask)
        }
    }

    /// A R2-1, A R1-5: an ordinary build of a Hide is recovered as the Hide, never as the withdrawn content, and with
    /// no eligible version Discard publishes a deletion. The decision's tombstone keeps its mark through its build, so
    /// a later Keep makes no branch of it.
    func testBuiltChangesKeepTheirClassification() async throws {
        let (library, macs) = try await makeMember()
        let hidden = Macs.id("built hide"), created = Macs.id("built tombstone")
        let first = try macs.item("A", hidden, ["A": 3], content: Macs.credential("SYNTHETIC-BUILT", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first,
                                   try macs.item("B", hidden, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-BUILT", value: "synthetic-w")),
                                   try macs.item("B", created, ["B": 2], content: Macs.credential("SYNTHETIC-NEW"))),
                       [.applied, .applied, .applied])
        let hiddenID = try credentialID(library, hidden), createdID = try credentialID(library, created)
        try library.vault.updateCredentialPermission(id: hiddenID, permission: .hidden, using: .allow)
        try library.vault.updateCredentialPermission(id: createdID, permission: .hidden, using: .allow)
        let ordinary = try build(library, macs)
        XCTAssertEqual(ordinary.count, 2, "ordinary builds, unconfirmed")
        XCTAssertEqual(try object(ordinary.first { $0.itemID == hidden }?.content).components.first?.value, .text("synthetic-w"))
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == hidden }), .discard)
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == created }), .discard)
        let covering = try build(library, macs)
        XCTAssertEqual(try object(covering.first { $0.itemID == hidden }?.content).components.first?.value, .text("synthetic-a"))
        XCTAssertEqual(try value(library, hiddenID), "synthetic-a")
        XCTAssertEqual(covering.first { $0.itemID == created }?.meaning, .deletion, "never the withdrawn content")
        XCTAssertNotNil(try stored(library, createdID).deletedAt)

        let later = try macs.item("B", created, ["B": 3], content: Macs.credential("SYNTHETIC-NEW", value: "later"))
        XCTAssertEqual(try receive(library, macs, later), [.held])
        try decide(library, try onlyHold(library), .keep)
        let kept = try build(library, macs)
        XCTAssertEqual(kept.map(\.itemID), [created], "no branch of the decision's tombstone")
    }

    /// A R2-2, A R1-6: Keep installs the waiting branch's cap at once, and a kept branch's recycle stays in the row
    /// while the branch is queued, through a second Keep, and once it is built and unconfirmed, through a conflict.
    func testKeptBranchesRestrictTheRowAtOnce() async throws {
        let (library, macs) = try await makeMember()
        let capped = Macs.id("capped at once"), twice = Macs.id("kept twice")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", capped, ["A": 3], content: Macs.credential("SYNTHETIC-CAP", permission: .allowed)),
                                   try macs.item("A", twice, ["A": 3], content: Macs.credential("SYNTHETIC-TWICE"))),
                       [.applied, .applied])
        let cappedID = try credentialID(library, capped), twiceID = try credentialID(library, twice)
        _ = try library.vault.updateTextCredential(id: cappedID, .init(name: "SYNTHETIC-CAP", value: "synthetic-here"),
                                                   using: .allow)
        try library.vault.updateCredentialPermission(id: cappedID, permission: .ask, using: .allow)
        try library.vault.deleteTextCredential(id: twiceID, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: twiceID, using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("B", capped, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-CAP", value: "b", permission: .allowed)),
                                   try macs.item("B", twice, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-TWICE", value: "one")),
                                   try macs.item("B", twice, ["A": 3, "B": 3], content: Macs.credential("SYNTHETIC-TWICE", value: "two"))),
                       [.held, .held, .held])
        try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == capped }), .keep)
        XCTAssertEqual(try library.row(cappedID), .ask, "the waiting edit's Ask caps the kept Allow at once")
        for _ in 0..<2 {
            try decide(library, try XCTUnwrap(try library.vault.syncHolds().first { $0.itemID == twice }), .keep)
            XCTAssertNotNil(try stored(library, twiceID).deletedAt, "the queued deletion branch keeps it recycled")
        }
        XCTAssertEqual(try library.row(cappedID), .ask)
        let built = try build(library, macs)
        XCTAssertTrue(built.contains { $0.kind == .branch && $0.originID == twice }, "built, unconfirmed")
        // A newer conflicting version replaces the first, which recomputes the row from what is open.
        for counter: UInt64 in [4, 5] {
            XCTAssertEqual(try receive(library, macs, try macs.item("A", twice, ["A": counter], content: Macs.credential(
                "SYNTHETIC-TWICE", value: "a\(counter)"))), [.conflict])
        }
        XCTAssertNotNil(try stored(library, twiceID).deletedAt, "the built deletion branch keeps it recycled")
    }

    /// Fable R1-4: a Hide made over a decision's built, unconfirmed version keeps the decision's mark, so a later
    /// Keep folds it in rather than making a branch of content the person never edited.
    func testAHideOverABuiltDecisionKeepsItsMark() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("hide over decision")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-MARK"))),
                       [.applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
            "SYNTHETIC-MARK", value: "one"))), [.held])
        try decide(library, try onlyHold(library), .keep)
        XCTAssertEqual(try build(library, macs).count, 1, "built, unconfirmed")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 3], content: Macs.credential(
            "SYNTHETIC-MARK", value: "two"))), [.held])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try decide(library, try onlyHold(library), .keep)
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.kind), [.credential], "no branch")
        XCTAssertEqual(try object(built.first?.content).components.first?.value, .text("two"))
        XCTAssertEqual(try object(built.first?.content).permission, .hidden, "the Hide stays the person's")
    }

    /// Fable R1-1: a permission a restore inherited from a withdrawn version is not the person's choice, so it goes
    /// with that version when a covering version applies.
    func testAPermissionInheritedFromAWithdrawnVersionGoesWithIt() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("inherited hidden")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-INHERITED")),
                                   try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-INHERITED", value: "b", permission: .hidden,
                                       deletedAt: Date(timeIntervalSince1970: 1_800_000_400)))),
                       [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.restoreRecycledTextCredential(id: id, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-INHERITED", value: "c"))), [.applied])
        XCTAssertEqual(try library.row(id), .ask)
        XCTAssertNil(try stored(library, id).deletedAt, "the restore stays")
        let built = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(built.content).permission, .ask)
        XCTAssertNil(try object(built.content).deletedAt)
    }

    /// A R2-3: a send replacing one that waited on a set-aside record waits too, until Ignore….
    func testAReplacementSendWaitsOnTheSetAsideRecord() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("replaced send")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-REPLACED")),
                                   try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-REPLACED",
                                                                                                      value: "b"))),
                       [.applied, .applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-REPLACED", value: "synthetic-here"), using: .allow)
        let edit = try XCTUnwrap(try build(library, macs).first)
        let name = SyncRecordName.item(item).text
        try library.vault.setSyncRecordsAside([SyncSetAsideRecord(recordName: name, systemFields: Data([1]))])
        XCTAssertTrue(try library.vault.waitSyncSend(itemID: item, digest: edit.digest, on: .setAside(recordName: name)))
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .discard)
        let replacement = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try library.vault.syncSendsDue(), [], "the set-aside record still holds it back")
        try library.vault.ignoreSyncSetAsideRecords(using: .allow)
        XCTAssertEqual(try library.vault.syncSendsDue().map(\.bytes), [replacement.bytes])
    }

    /// A R1-4: Discard over a recycled fallback publishes the recycle it restores.
    func testDiscardPublishesTheFallbacksRecycle() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("recycled fallback")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential(
                                       "SYNTHETIC-RECYCLED-FB", deletedAt: Date(timeIntervalSince1970: 1_800_000_300))),
                                   try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-RECYCLED-FB",
                                                                                                      value: "b"))),
                       [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .discard)
        XCTAssertNotNil(try stored(library, id).deletedAt)
        XCTAssertNotNil(try object(try XCTUnwrap(try build(library, macs).first).content).deletedAt, "the same recycle")
    }

    /// A R1-2: a covering side stored before the departure takes a recycle made on the withdrawn version with it,
    /// with no fallback, so no conflict is left stuck.
    func testWithdrawalMovesAChangeOntoACoveringSideItFindsStored() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("moved at withdrawal")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-MOVED"))),
                       [.applied])
        let id = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        let covering = try macs.item("A", item, ["A": 1, "B": 2], content: Macs.credential("SYNTHETIC-MOVED", value: "a"))
        XCTAssertEqual(try receive(library, macs, covering), [.conflict])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertNotNil(try stored(library, id).deletedAt, "this Mac's recycle stays")
        let built = try XCTUnwrap(try build(library, macs).first)
        XCTAssertNotNil(try object(built.content).deletedAt)
        try assertFresh(built, over: [covering.version.vector], macs)
    }

    /// A R2-4: an understood newer format that fails validation is set aside, with its system fields, and no longer
    /// stops its item's builds.
    func testAnUnderstoodButInvalidNewerFormatIsSetAside() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("invalid newer")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-INVALID"))),
                       [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-INVALID", value: "synthetic-here"), using: .allow)
        let invalid = try macs.item("A", item, ["A": 2], content: Data("{}".utf8))
        try library.store.writeSyncTables {
            try $0.hold(SyncInboundItem(version: invalid.version, wrapEpoch: 1, systemFields: Data([3])), reason: .newerFormat)
        }
        XCTAssertEqual(try build(library, macs), [])
        let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [.setAside])
        XCTAssertEqual(try library.vault.syncSetAsideRecords(),
                       [SyncSetAsideRecord(recordName: SyncRecordName.item(item).text, systemFields: Data([3]))])
        XCTAssertEqual(try build(library, macs).count, 1, "builds again")
    }

    /// F R2-1: a Hide made over a withdrawn version with no fallback is no deletion here.
    func testAHideOverAWithdrawnVersionIsNoDeletion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("hidden no fallback")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-LABEL"))),
                       [.applied])
        try library.vault.updateCredentialPermission(id: try credentialID(library, item), permission: .hidden, using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-LABEL", value: "a"))), [.conflict])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try conflict(library).kind, .edit)
    }

    // MARK: Round 4

    /// Astra R1-1 = Fable R1-1 (round 4): the branch Keep released is published again after the kept version, with
    /// a fresh counter on its own vector, so a second Mac shows the conflict and its cap whichever it takes first.
    func testAReleasedBranchStaysAConflictOnEveryMacInEitherOrder() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("released branch")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-RELEASED"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-RELEASED", value: "synthetic-here"), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
            "SYNTHETIC-RELEASED", value: "synthetic-b", permission: .allowed))), [.conflict])
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .keep)
        XCTAssertFalse(try conflict(library).isReady, "until the branch is published again")
        let built = try build(library, macs)
        let kept = try XCTUnwrap(built.first { $0.itemID == item })
        let republished = try XCTUnwrap(built.first { $0.itemID == branch.itemID })
        XCTAssertEqual(republished.kind, .branch)
        XCTAssertEqual(republished.vector.compare(kept.vector), .concurrent)
        XCTAssertEqual(republished.vector.compare(branch.vector), .dominates)
        XCTAssertEqual(try object(republished.content).components.first?.value, .text("synthetic-here"))
        XCTAssertFalse(try conflict(library).isReady, "built, not yet confirmed")
        try confirm(library, built)
        XCTAssertTrue(try conflict(library).isReady)
        // The branch's reason, from its item, with its content's cap (Astra R1-6).
        let reasons = { (library: SyncPermissionLibrary, id: String) in
            try library.state(id).reasons.filter { $0.kind == .conflict }
        }
        let here = try reasons(library, try credentialID(library, item))
        XCTAssertEqual(here.map(\.source), [branch.itemID.rawValue])
        XCTAssertEqual(here.map(\.cap), [.ask])

        for order in [[first, arrival(kept), arrival(branch), arrival(republished)],
                      [first, arrival(branch), arrival(kept), arrival(republished)],
                      [first, arrival(republished), arrival(kept)],
                      [first, arrival(republished), arrival(kept), arrival(branch)]] {
            let other = try secondMac(library)
            for arrival in order {
                _ = try other.vault.applySyncItems([arrival], context: macs.context(excluded: try other.vault.syncHeldDigests()))
            }
            XCTAssertEqual(try other.vault.syncConflicts().map(\.source), [branch.itemID.rawValue],
                           "the conflict, whichever came first")
            let id = try credentialID(other, item)
            XCTAssertEqual(try reasons(other, id).map(\.source), [branch.itemID.rawValue], "with its source")
            XCTAssertEqual(try reasons(other, id).map(\.cap), [.ask], "and its cap")
            XCTAssertEqual(try value(other, id), "synthetic-b")
        }
    }

    /// Fable R1-8: a permission chosen in a built change stays the person's under a later recycle, so Discard to
    /// an Allow fallback keeps the Ask. With Use Allow from other Macs on, the choice is Allow to Ask; with it off,
    /// where B's Allow would already show as Ask, an unhide of B's Hidden version to Ask.
    func testAChosenPermissionInABuiltChangeSurvivesALaterRecycle() async throws {
        for (allowRemote, removed) in [(true, CredentialPermission.allowed), (false, .hidden)] {
            let (library, macs) = try await makeMember(allowRemote: allowRemote)
            let item = Macs.id("built choice \(allowRemote)")
            XCTAssertEqual(try receive(library, macs,
                                       try macs.item("A", item, ["A": 3], content: Macs.credential(
                                           "SYNTHETIC-CHOICE", permission: .allowed)),
                                       try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                                           "SYNTHETIC-CHOICE", value: "b", permission: removed))),
                           [.applied, .applied])
            let id = try credentialID(library, item)
            try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
            XCTAssertEqual(try build(library, macs).count, 1, "built, unconfirmed")
            try library.vault.deleteTextCredential(id: id, using: .allow)
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            try decide(library, try onlyHold(library), .discard)
            XCTAssertEqual(try library.row(id), .ask, "allowRemote \(allowRemote)")
            XCTAssertNotNil(try stored(library, id).deletedAt)
            let covering = try XCTUnwrap(try build(library, macs).first)
            XCTAssertEqual(try object(covering.content).permission, .ask, "the person's Ask, allowRemote \(allowRemote)")
            XCTAssertNotNil(try object(covering.content).deletedAt)
        }
    }

    /// Fable R1-2 = Astra R1-4: Discard of a held version this Mac never applied publishes an unhide made on eligible
    /// content as chosen, so the row and the covering version agree.
    func testDiscardKeepsAnUnhideMadeOnEligibleContent() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("unhidden")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(
            "SYNTHETIC-UNHIDDEN", permission: .hidden))), [.applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
            "SYNTHETIC-UNHIDDEN", value: "b", permission: .hidden))), [.held])
        try decide(library, try onlyHold(library), .discard)
        XCTAssertEqual(try library.row(id), .ask)
        let covering = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(covering.content).permission, .ask, "as the row")
    }

    /// Fable R1-1, kept by round 4: a permission the person chose over a withdrawn version only makes its fallback's
    /// stricter, so an Allow chosen there leaves a Hidden fallback Hidden, here and in the covering version.
    func testAChoiceMadeOverAWithdrawnVersionNeverLoosensItsFallback() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("chosen over withdrawn")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential(
                                       "SYNTHETIC-OVER", permission: .hidden)),
                                   try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-OVER", value: "b"))),
                       [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try decide(library, try onlyHold(library), .discard)
        XCTAssertEqual(try library.row(id), .hidden)
        let covering = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(try object(covering.content).permission, .hidden)
    }

    /// Astra R2-3: a recycle clock the row already had is the one it keeps when this Mac's recycle moves onto a
    /// covering version.
    func testACoveringVersionKeepsAnExistingRecycleClock() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("clocked")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-CLOCK")),
                                   try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential(
                                       "SYNTHETIC-CLOCK", value: "b"))),
                       [.applied, .applied])
        let id = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        // A clock an earlier recycle from sync started, distinct from any this test's writes would start.
        let started = sharedDateFormatter.string(from: Date(timeIntervalSince1970: 1_700_000_000))
        try library.store.writeSyncTables { try $0.save(.recycle, [id, started], payload: Data()) }
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential(
            "SYNTHETIC-CLOCK", value: "c"))), [.applied])
        XCTAssertNotNil(try stored(library, id).deletedAt, "this Mac's recycle stays")
        XCTAssertEqual(try library.store.readSyncTables { try $0.recycleClock(credentialID: id) }, started)
    }
}
