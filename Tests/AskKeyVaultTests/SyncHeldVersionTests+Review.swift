import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Regressions from the cross-review of #464: withdrawn content, decision order, cleanup holds, newer formats,
/// covered holds, set-aside markers and unknown versions.
extension SyncHeldVersionTests {
    /// F R1-1, A R1-2: with the withdrawn version and a later held one on one item, the later one waits; in every
    /// order of choices the row and the built content are eligible or kept content, on one covering vector.
    func testTwoHoldsOnOneItemDecideTheWithdrawnOneFirst() async throws {
        let orders: [(SyncHoldChoice, SyncHoldChoice)] = [(.discard, .discard), (.keep, .discard), (.discard, .keep)]
        for (first, second) in orders {
            let (library, macs) = try await makeMember()
            let item = Macs.id("two holds")
            let fallback = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-TWO", value: "synthetic-a"))
            let withdrawn = try macs.item("B", item, ["A": 3, "B": 5], content: Macs.credential("SYNTHETIC-TWO",
                                                                                                value: "synthetic-w"))
            XCTAssertEqual(try receive(library, macs, fallback, withdrawn), [.applied, .applied])
            let id = try credentialID(library, item)
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            let later = try macs.item("B", item, ["A": 2, "B": 7], content: Macs.credential("SYNTHETIC-TWO", value: "synthetic-h"))
            XCTAssertEqual(try receive(library, macs, later), [.held])
            let holds = try library.vault.syncHolds()
            let applied = try XCTUnwrap(holds.first { $0.digest == withdrawn.version.digest })
            let arrived = try XCTUnwrap(holds.first { $0.digest == later.version.digest })
            XCTAssertTrue(applied.isReady)
            XCTAssertFalse(arrived.isReady, "the withdrawn version is decided first")
            XCTAssertThrowsError(try decide(library, arrived, .discard)) {
                XCTAssertEqual($0 as? SyncResolutionError, .notReady)
            }
            try decide(library, applied, first)
            try decide(library, try onlyHold(library), second)
            let expected = second == .keep ? "synthetic-h" : first == .keep ? "synthetic-w" : "synthetic-a"
            XCTAssertEqual(try value(library, id), expected, "\(first) then \(second)")
            let built = try build(library, macs)
            XCTAssertEqual(built.count, 1, "no branch: \(first) then \(second)")
            XCTAssertEqual(try object(built[0].content).components.first?.value, .text(expected))
            try assertFresh(built[0], over: [withdrawn.version.vector, later.version.vector, fallback.version.vector], macs)
        }
    }

    /// A R1-3: Discarding a withdrawn deletion restores the credential, and its covering update and later edits
    /// build.
    func testDiscardingAWithdrawnDeletionRestoresTheCredentialAndLaterEditsBuild() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("withdrawn deletion")
        let live = try macs.item("A", item, ["A": 4], content: Macs.credential("SYNTHETIC-DELETED", value: "synthetic-a"))
        let deletion = try macs.item("B", item, ["A": 4, "B": 2], content: nil)
        XCTAssertEqual(try receive(library, macs, live, deletion), [.applied, .applied])
        let id = try credentialID(library, item)
        XCTAssertNotNil(try stored(library, id).deletedAt)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try withdraw(library, macs), [deletion.version.digest])
        try decide(library, try onlyHold(library), .discard)
        XCTAssertNil(try stored(library, id).deletedAt, "out of the Recycle Bin")
        XCTAssertEqual(try value(library, id), "synthetic-a")
        let covering = try build(library, macs)
        XCTAssertEqual(covering.count, 1)
        XCTAssertEqual(covering.first?.meaning, .version)
        try assertFresh(try XCTUnwrap(covering.first), over: [deletion.version.vector, live.version.vector], macs)
        try confirm(library, covering)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-DELETED", value: "synthetic-edit"),
                                                   using: .allow)
        let edit = try build(library, macs)
        XCTAssertEqual(try object(edit.first?.content).components.first?.value, .text("synthetic-edit"))
    }

    /// A R1-1: a held cleanup tombstone offers only Discard, which decides it against its branch alone.
    func testAHeldCleanupOffersOnlyDiscardAndLeavesTheOriginalLive() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("cleaned origin"), branchID = Macs.id("cleaned branch")
        let origin = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-CLEANED", value: "synthetic-a"))
        let branch = try macs.item("B", branchID, ["B": 2], kind: .branch, origin: item,
                                   content: Macs.credential("SYNTHETIC-CLEANED", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, origin, branch), [.applied, .conflict])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        let cleanup = try macs.item("B", branchID, ["A": 3, "B": 3], kind: .branch, origin: item,
                                    resolves: [origin.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.held])
        let hold = try onlyHold(library)
        XCTAssertEqual(hold.kind, .cleanup)
        XCTAssertEqual(hold.choices, [.discard])
        XCTAssertThrowsError(try decide(library, hold, .keep)) {
            XCTAssertEqual($0 as? SyncResolutionError, .choiceNotOffered)
        }
        try decide(library, hold, .discard)
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertNil(try stored(library, id).deletedAt, "the original stays live")
        XCTAssertEqual(try value(library, id), "synthetic-a")
        XCTAssertFalse(try intents(library).contains { $0.itemID == item.rawValue }, "nothing over the original")
    }

    /// F R1-3, A R1-9: only a record fetched under the name clears a set-aside marker; held collisions and newer
    /// formats offered again from this Mac's own rows never do.
    func testASetAsideMarkerSurvivesLocalReoffers() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-HOLDER", .ask)
        let collidedID = Macs.id("collided"), newerID = Macs.id("newer here")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", collidedID, ["B": 1], content: Macs.credential(
            "SYNTHETIC-HOLDER"))), [.collision])
        let understood = try macs.item("A", newerID, ["A": 1], content: Macs.credential("SYNTHETIC-NEWER-HERE"))
        try library.store.writeSyncTables { try $0.hold(understood, reason: .newerFormat) }
        let names = [SyncRecordName.item(collidedID).text, SyncRecordName.item(newerID).text].sorted()
        try library.vault.setSyncRecordsAside(names.map { SyncSetAsideRecord(recordName: $0, systemFields: Data([1])) })
        let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try library.vault.retrySyncCollisions(context: context), [.collision])
        XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [.applied])
        XCTAssertEqual(try library.vault.syncSetAsideRecords().map(\.recordName), names)

        let fetched = try macs.item("A", newerID, ["A": 2], content: Macs.credential("SYNTHETIC-NEWER-HERE", value: "a2"))
        XCTAssertEqual(try receive(library, macs, fetched), [.applied])
        XCTAssertEqual(try library.vault.syncSetAsideRecords().map(\.recordName), [SyncRecordName.item(collidedID).text])
    }

    /// A R1-4: a newer content format from a removed Mac is held as a newer format: no decision is offered, no
    /// automatic Discard replaces it, and it stops every build of its item.
    func testANewerFormatVersionFromARemovedMacIsNeverReplaced() async throws {
        let (library, macs) = try await makeMember()
        let team = Macs.id("newer group"), item = Macs.id("newer credential")
        XCTAssertEqual(try receive(library, macs, try group(macs, "A", team, ["A": 1], "SYNTHETIC-TEAM"),
                                   try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-NEWER"))),
                       [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs,
                                   try macs.item("B", team, ["A": 1, "B": 1], kind: .group, content: Data("{}".utf8),
                                                 contentFormat: 2),
                                   try macs.item("B", item, ["A": 1, "B": 1], content: Data("{}".utf8), contentFormat: 2)),
                       [.newer, .newer])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-NEWER", value: "synthetic-here"),
                                                   using: .allow)
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertEqual(try library.store.readSyncTables { try $0.heldRows(reason: .newerFormat).count }, 2)
    }

    /// A R1-5: beside an unsent local edit, a covering version that lands as a conflict side covers the held
    /// version in either arrival order, and the edit's branch builds.
    func testCoveredHoldsCloseInEitherOrderBesideAnUnsentEdit() async throws {
        let (library, macs) = try await makeMember()
        let heldFirst = Macs.id("held first"), coveringFirst = Macs.id("covering first")
        for (item, name) in [(heldFirst, "SYNTHETIC-ONE"), (coveringFirst, "SYNTHETIC-TWO")] {
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 3], content: Macs.credential(name))),
                           [.applied])
            _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                       .init(name: name, value: "synthetic-here"), using: .allow)
        }
        try await macs.remove("B", by: "A")
        func versions(_ item: SyncID, _ name: String) throws -> (held: SyncInboundItem, covering: SyncInboundItem) {
            (try macs.item("B", item, ["A": 3, "B": 4], content: Macs.credential(name, value: "synthetic-b")),
             try macs.item("A", item, ["A": 5, "B": 4], content: Macs.credential(name, value: "synthetic-c")))
        }
        let one = try versions(heldFirst, "SYNTHETIC-ONE"), two = try versions(coveringFirst, "SYNTHETIC-TWO")
        XCTAssertEqual(try receive(library, macs, one.held, one.covering), [.held, .conflict])
        XCTAssertEqual(try receive(library, macs, two.covering, two.held), [.conflict, .ignored])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try build(library, macs).filter { $0.kind == .branch }.count, 2, "both edits branch")
    }

    /// F R1-6: Discard on a credential bound here with no known version publishes its row as an update on the
    /// covering base; it neither recycles the credential nor publishes a tombstone.
    func testDiscardOnACredentialWithNoKnownVersionPublishesItsRow() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let id = try library.create("SYNTHETIC-LINKED", .ask)
        try library.bind([id], as: .link(remote: .ask))
        let item = try XCTUnwrap(try library.boundRecords().first { $0.credentialID == id }).itemID
        try await macs.remove("C", by: "A")
        let held = try macs.item("C", item, ["C": 4], content: Macs.credential("SYNTHETIC-LINKED", value: "synthetic-c"))
        XCTAssertEqual(try apply(library, macs, held), [.held])
        try decide(library, try onlyHold(library), .discard)
        XCTAssertNil(try stored(library, id).deletedAt)
        XCTAssertEqual(try value(library, id), "synthetic-SYNTHETIC-LINKED")
        let intent = try XCTUnwrap(try intents(library).first)
        XCTAssertEqual(intent.action, .update)
        XCTAssertEqual(try object(intent.revision).components.first?.value, .text("synthetic-SYNTHETIC-LINKED"))
        XCTAssertEqual(try intent.base?.vector(), held.version.vector)
    }

    /// A R2-1: a Hide made over a withdrawn version is no content of this Mac's. An eligible version that covers
    /// the withdrawn one applies instead of meeting the Hide as a conflict, and the Hide is published over it, so
    /// the withdrawn content reaches no branch.
    func testACoveringVersionAppliesOverAHideMadeOnAWithdrawnVersion() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("hidden withdrawn")
        let first = try macs.item("A", item, ["A": 3], content: Macs.credential("SYNTHETIC-COVERED-HIDE", value: "synthetic-a"))
        let withdrawn = try macs.item("B", item, ["A": 3, "B": 2], content: Macs.credential("SYNTHETIC-COVERED-HIDE",
                                                                                            value: "synthetic-w"))
        XCTAssertEqual(try receive(library, macs, first, withdrawn), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential("SYNTHETIC-COVERED-HIDE",
                                                                                           value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, covering), [.applied])
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try value(library, id), "synthetic-c")
        XCTAssertEqual(try library.row(id), .hidden)
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1)
        XCTAssertEqual(try object(built[0].content).components.first?.value, .text("synthetic-c"))
        XCTAssertEqual(try object(built[0].content).permission, .hidden)
        try assertFresh(built[0], over: [covering.version.vector], macs)
    }

    /// A R1-11, F R1-8: a waiting change that cannot build is never parked out of sight by Keep.
    func testAWaitingChangeThatCannotBuildIsNotParkedByKeep() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("too large")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-LARGE"))), [.applied])
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item),
                                                   .init(name: "SYNTHETIC-LARGE", value: "synthetic-large", privateNotes: notes),
                                                   using: .allow)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["A": 1, "B": 2], content: Macs.credential(
            "SYNTHETIC-LARGE", value: "synthetic-b"))), [.held])
        XCTAssertEqual(try onlyHold(library).choices, [.discard])
    }
}
