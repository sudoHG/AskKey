import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Set-aside records and Ignore, newer-format holds, held wrapping and the Discard a collision shares with a hold.
extension SyncHeldVersionTests {
    func testASendThatMeetsASetAsideRecordWaitsUntilIgnoreSavesOverIt() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("set aside")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-ASIDE"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-ASIDE", value: "synthetic-here"),
                                                   using: .allow)
        let built = try build(library, macs)
        let name = SyncRecordName.item(item).text
        XCTAssertFalse(try library.vault.waitSyncSend(itemID: item, digest: built[0].digest, on: .setAside(recordName: name)),
                       "nothing is set aside under that name yet")
        try library.vault.setSyncRecordsAside([SyncSetAsideRecord(recordName: name, systemFields: Data([1]))])
        XCTAssertTrue(try library.vault.waitSyncSend(itemID: item, digest: built[0].digest, on: .setAside(recordName: name)))
        XCTAssertEqual(try library.vault.syncSendsDue(), [])

        XCTAssertThrowsError(try library.vault.ignoreSyncSetAsideRecords(using: .deny))
        XCTAssertEqual(try library.vault.syncSendsDue(), [])
        XCTAssertEqual(try library.vault.ignoreSyncSetAsideRecords(using: .allow), [name])
        XCTAssertEqual(try library.vault.syncSendsDue().map(\.bytes), [built[0].bytes], "Ignore releases the send")
        try library.vault.setSyncRecordsAside([SyncSetAsideRecord(recordName: name, systemFields: Data([1]))])
        XCTAssertEqual(try library.vault.syncSetAsideRecords().map(\.ignored), [true], "the same record stays ignored")
        try library.vault.setSyncRecordsAside([SyncSetAsideRecord(recordName: name, systemFields: Data([2]))])
        XCTAssertEqual(try library.vault.syncSendsDue(), [], "another record under the name needs Ignore again")

        // A version under that name that opens and verifies means it is set aside no more.
        let later = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-ASIDE", value: "synthetic-a2"))
        XCTAssertEqual(try receive(library, macs, later), [.conflict])
        XCTAssertEqual(try library.vault.syncSetAsideRecords(), [])
    }

    /// #455 Fable R2-2: a newer-format hold stops every build for its item until this reader understands the
    /// format; then it is offered again as any arrival, its hold goes, and the intent builds again.
    func testANewerFormatHoldIsOfferedAgainOnceThisReaderUnderstandsIt() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("newer"), other = Macs.id("still newer")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-NEWER"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        let id = try credentialID(library, item)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-NEWER", value: "synthetic-here"),
                                                   using: .allow)
        // What an older reader held as newer, which this one understands.
        let understood = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-NEWER", value: "a2"))
        try library.store.writeSyncTables { try $0.hold(understood, reason: .newerFormat) }
        let newer = try macs.item("A", other, ["A": 1], content: Data("{}".utf8), contentFormat: 2)
        XCTAssertEqual(try receive(library, macs, newer), [.newer])
        XCTAssertEqual(try build(library, macs), [], "the hold stops every build of its item")

        let context = try macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [.conflict])
        let held = try library.store.readSyncTables { try $0.heldRows(reason: .newerFormat).map { try $0.version.digest } }
        XCTAssertEqual(held, [newer.version.digest], "only the format this reader still lacks stays held")
        XCTAssertEqual(try library.vault.retrySyncNewerFormats(context: context), [], "nothing left to offer")
        XCTAssertEqual(try build(library, macs).map(\.kind), [.branch], "the intent builds again")
    }

    /// #457 Fable R1-6: a held arrival offered again takes a newer wrap epoch and its system fields.
    func testAHeldArrivalOfferedAgainTakesANewerWrapEpochAndSystemFields() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-HOLDER", .ask)
        let collided = try macs.item("B", Macs.id("collided"), ["B": 1], content: Macs.credential("SYNTHETIC-HOLDER"))
        let ended = try macs.item("B", Macs.id("ended"), ["B": 2], content: Macs.credential("SYNTHETIC-ENDED"))
        XCTAssertEqual(try receive(library, macs, collided), [.collision])
        try offerAgain(library, macs, collided, outcome: .collision)
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, ended), [.held])
        try offerAgain(library, macs, ended, outcome: .held)
    }

    private func offerAgain(_ library: SyncPermissionLibrary, _ macs: Macs, _ held: SyncInboundItem,
                            outcome: SyncApplyOutcome, file: StaticString = #filePath, line: UInt = #line) throws {
        let newer = SyncInboundItem(version: held.version, wrapEpoch: 2, systemFields: Data([7]))
        let older = SyncInboundItem(version: held.version, wrapEpoch: 1, systemFields: Data([9]))
        XCTAssertEqual(try receive(library, macs, newer), [outcome], file: file, line: line)
        XCTAssertEqual(try receive(library, macs, older), [outcome], file: file, line: line)
        let stored = try library.store.readSyncTables {
            try $0.heldRow(itemID: held.version.itemID, digest: held.version.digest)?.arrival
        }
        XCTAssertEqual(stored?.version.wrapEpoch, 2, file: file, line: line)
        XCTAssertEqual(stored?.version.systemFields, Data([7]), file: file, line: line)
        XCTAssertEqual(stored?.decided, false, file: file, line: line)
    }

    /// #462: a collision's Discard is a hold's Discard. A version built here that waits is taken over, and the
    /// covering version dominates both it and the held arrival.
    func testACollisionDiscardTakesOverAWaitingSendAsAHoldsDiscardDoes() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-HOLDER", .ask)
        let ownID = try library.create("SYNTHETIC-OWN", .ask)
        let own = try XCTUnwrap(try build(library, macs).first { try object($0.content).name == "SYNTHETIC-OWN" })
        let renamed = try macs.item("B", own.itemID, ["Here": own.vector.counter(for: try here(macs)), "B": 1],
                                    content: Macs.credential("SYNTHETIC-HOLDER", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, renamed), [.collision])
        XCTAssertTrue(try library.vault.waitSyncSend(itemID: own.itemID, digest: own.digest,
                                                     on: .held(digest: renamed.version.digest.rawValue)))
        try library.vault.resolveSyncCollision(itemID: own.itemID, digest: renamed.version.digest, choice: .discard,
                                               renameSuffix: { _ in "(from B)" }, using: .allow)
        XCTAssertFalse(try library.vault.syncBuiltVersions().contains { $0.bytes == own.bytes })
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == own.itemID })
        try assertFresh(built, over: [renamed.version.vector, own.vector], macs)
        XCTAssertEqual(try object(built.content).name, "SYNTHETIC-OWN")
        XCTAssertEqual(try value(library, ownID), "synthetic-SYNTHETIC-OWN")
    }

    /// #467 Astra R2-2: Rename and Keep Both apply the held arrival, which dominates the waiting version built here.
    /// That version retires at once, as at an apply, so no send carries it, and the covering version dominates the
    /// arrival.
    func testACollisionRenameOrKeepBothRetiresAWaitingSendItsArrivalDominates() async throws {
        for choice in [SyncCollisionChoice.rename("SYNTHETIC-WAITING-RENAMED"), .keepBoth] {
            let (library, macs) = try await makeMember()
            try library.create("SYNTHETIC-HOLDER", .ask)
            try library.create("SYNTHETIC-OWN", .ask)
            let own = try XCTUnwrap(try build(library, macs).first { try object($0.content).name == "SYNTHETIC-OWN" })
            let renamed = try macs.item("B", own.itemID, ["Here": own.vector.counter(for: try here(macs)), "B": 1],
                                        content: Macs.credential("SYNTHETIC-HOLDER", value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, renamed), [.collision], "\(choice)")
            XCTAssertTrue(try library.vault.waitSyncSend(itemID: own.itemID, digest: own.digest,
                                                         on: .held(digest: renamed.version.digest.rawValue)))
            try library.vault.resolveSyncCollision(itemID: own.itemID, digest: renamed.version.digest, choice: choice,
                                                   renameSuffix: { _ in "(from B)" }, using: .allow)
            XCTAssertFalse(try library.vault.syncBuiltVersions().contains { $0.bytes == own.bytes }, "\(choice)")
            XCTAssertFalse(try library.vault.syncSendsDue().contains { $0.bytes == own.bytes }, "\(choice)")
            let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == own.itemID }, "\(choice)")
            try assertFresh(built, over: [renamed.version.vector], macs)
            XCTAssertEqual(try object(built.content).components.first?.value, .text("synthetic-b"), "\(choice)")
        }
    }
}
