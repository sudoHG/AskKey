import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What an earlier membership left ends when this Mac becomes a member again, of the same library or of another
/// (credential-sync spec → Local storage → Becoming a member). Synthetic values only.
final class SyncEarlierMembershipTests: SyncConflictTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    /// A library that a membership left with every kind of leftover: a version of B's applied, one built here and one still
    /// pending, a conflict, a collision, a hold with the credential that it withdrew, a set-aside record, a recycled
    /// credential and a group; and in each table that goes a row that does not open.
    private func makeLeftovers() async throws -> (SyncPermissionLibrary, Macs) {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let vault = library.vault
        try library.create("SYNTHETIC-BUILT", .allowed)
        try vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        try build(library, macs)
        _ = try remoteCredential(library, macs, "SYNTHETIC-APPLIED")
        let (broken, _) = try remoteCredential(library, macs, "SYNTHETIC-BROKEN")
        try library.create("SYNTHETIC-PENDING", .ask)
        let brokenSend = try library.create("SYNTHETIC-BROKEN-SEND", .ask)
        let recycled = try library.create("SYNTHETIC-RECYCLED", .ask)
        try vault.deleteTextCredential(id: recycled, using: .allow)
        _ = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        let taken = try macs.item("B", Macs.id("taken name"), ["B": 9], content: Macs.credential("SYNTHETIC-PENDING", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, taken), [.collision])

        let withdrawn = Macs.id("withdrawn"), brokenHold = Macs.id("broken hold")
        let fromC = try macs.item("C", withdrawn, ["C": 1], content: Macs.credential("SYNTHETIC-WITHDRAWN", permission: .allowed))
        let alsoFromC = try macs.item("C", brokenHold, ["C": 2], content: Macs.credential("SYNTHETIC-BROKEN-HOLD"))
        XCTAssertEqual(try receive(library, macs, fromC, alsoFromC), [.applied, .applied])
        try await macs.remove("C", by: "A")
        let context = try macs.context(excluded: vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try vault.withdrawSyncVersions(context: context).count, 2)

        try vault.setSyncRecordsAside([.init(recordName: "i_first", systemFields: nil), .init(recordName: "i_second", systemFields: nil)])
        let sendItem = try itemID(of: intent(library, credential: brokenSend))
        try breakRow(library, "sync_records", "item_id", broken.version.itemID.rawValue)
        try breakRow(library, "sync_held", "item_id", brokenHold.rawValue)
        try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(sendItem).text)
        try breakRow(library, "sync_set_aside", "record_name", "i_second")
        try vault.saveSyncCounterMark(4_096)
        return (library, macs)
    }

    /// Ends the membership, and binds this Mac to `next` without making it a member yet.
    private func rejoin(_ library: SyncPermissionLibrary, _ next: SyncID) throws {
        try library.store.writeSyncTables { try $0.endBinding(.left) }
        _ = try library.vault.beginSyncBinding(libraryID: next, userRecordName: "synthetic")
    }

    /// Becomes a member of `libraryID` as a founding does: every credential here gets a new item.
    private func becomeMember(_ library: SyncPermissionLibrary, of libraryID: SyncID) throws {
        try library.vault.initializeSyncPermissions(
            libraryID: libraryID, allowRemote: true,
            bindings: try library.store.fetchAllCredentialsIncludingRecycled().map {
                .init(credentialID: $0.id, itemID: .random(), binding: .local)
            })
    }

    /// Nothing of the earlier membership is offered, waits, or is asked about, and everything here is published once.
    private func assertPublishedOnce(_ library: SyncPermissionLibrary, _ macs: Macs, epoch: UInt32, _ message: String) throws {
        let vault = library.vault
        XCTAssertEqual(try vault.syncConflicts(), [], message)
        XCTAssertEqual(try vault.syncHolds(), [], message)
        XCTAssertEqual(try vault.syncCollisions(), [], message)
        XCTAssertEqual(try vault.syncSetAsideRecords(), [], message)
        XCTAssertEqual(try vault.syncUnreadableRecords(), [], message)
        XCTAssertEqual(try vault.syncUnreadableHolds(), [], message)
        XCTAssertEqual(try vault.syncSendsDue(), [], message)
        let credentials = try library.store.fetchAllCredentialsIncludingRecycled()
        XCTAssertEqual(try library.boundRecords().count, credentials.count, message)

        let built = try build(library, macs, libraryID: macs.libraryID, epoch: epoch)
        let names = try built.filter { $0.kind == .credential }.map { try object($0.content).name }
        XCTAssertEqual(names.sorted(), ["SYNTHETIC-APPLIED", "SYNTHETIC-BROKEN", "SYNTHETIC-BROKEN-HOLD", "SYNTHETIC-BROKEN-SEND",
                                        "SYNTHETIC-BUILT", "SYNTHETIC-CONFLICT", "SYNTHETIC-PENDING", "SYNTHETIC-RECYCLED",
                                        "SYNTHETIC-WITHDRAWN"], message)
        XCTAssertEqual(try built.filter { $0.kind == .group }.map { try groupObject($0.content).name }, ["SYNTHETIC-TEAM"], message)
        XCTAssertEqual(built.count, 10, message)
        XCTAssertEqual(Set(built.map(\.writerAdmission)), [try XCTUnwrap(macs.admissions["Here"])], message)
        XCTAssertEqual(Set(built.map(\.libraryID)), [macs.libraryID], message)
        let contents = try built.filter { $0.kind == .credential }.map { try object($0.content) }
        func content(_ name: String) throws -> BackupSnapshot.Credential { try XCTUnwrap(contents.first { $0.name == name }) }
        XCTAssertEqual(try content("SYNTHETIC-WITHDRAWN").permission, .hidden, "\(message): the cap stays in the row")
        XCTAssertEqual(try content("SYNTHETIC-BUILT").permission, .allowed, message)
        XCTAssertEqual(try content("SYNTHETIC-CONFLICT").components.map(\.value), [.text("synthetic-local")], message)
        XCTAssertNotNil(try content("SYNTHETIC-RECYCLED").deletedAt, message)

        for version in built {
            XCTAssertTrue(try vault.confirmSyncVersion(itemID: version.itemID, digest: version.digest, wrapEpoch: epoch,
                                                       systemFields: nil, permit: macs.permit), message)
        }
        XCTAssertEqual(try build(library, macs, libraryID: macs.libraryID, epoch: epoch), [], message)
        let status = try vault.syncOutboundStatus(writer: here(macs))
        XCTAssertEqual(status, { var done = SyncOutboundStatus(); (done.confirmedCount, done.itemCount) = (10, 10); return done }(), message)
    }

    func testASecondJoinOfTheSameLibraryPublishesEverythingUnderItsOwnAdmission() async throws {
        let (library, macs) = try await makeLeftovers(), vault = library.vault
        let counters = try vault.syncCounters(), events = try events(library)
        XCTAssertEqual(try vault.syncDecisionsEnding(), 3, "the conflict, the collision and the hold that opens")
        try await macs.remove("Here", by: "A")
        try await macs.add("Here", by: "A")
        func rows() throws -> [Int?] {
            let store = try library.store
            return try store.db.read { db in
                try ["records", "held", "outbound", "set_aside"].map { try Int.fetchOne(db, sql: "SELECT count(*) FROM sync_\($0)") }
            }
        }
        let before = try rows()
        try rejoin(library, macs.libraryID)
        XCTAssertEqual(try vault.syncDecisionsEnding(joining: macs.libraryID), 0, "the library still has them")
        XCTAssertEqual(try rows(), before, "a join that is given up leaves everything as it was")

        let append = SyncPendingAppend(statement: macs.statements[0].bytes, envelopes: nil, enrollmentTag: nil, recoveryEnvelope: nil)
        try vault.storeSyncAppend(append, binding: XCTUnwrap(vault.syncBinding()?.id))

        try becomeMember(library, of: macs.libraryID)
        XCTAssertEqual(try library.store.readSyncTables { try $0.pendingAppend() }, append, "a statement is no item's")
        try assertPublishedOnce(library, macs, epoch: 3, "joined again")
        XCTAssertEqual(try vault.syncCounters(), counters, "they never fall")
        XCTAssertEqual(try self.events(library), events)

        // What a member asks for again clears nothing.
        let bound = try library.boundRecords()
        try library.vault.initializeSyncPermissions(libraryID: macs.libraryID, allowRemote: true, bindings: [])
        XCTAssertEqual(try library.boundRecords(), bound)
    }

    func testAFoundingAfterAnotherLibraryPublishesEverythingIntoItsOwn() async throws {
        for begins in [true, false] {
            let (library, _) = try await makeLeftovers(), message = begins ? "a binding that was joining" : "no binding"
            let next = try Macs(libraryID: .random())
            try await next.found("Here")
            XCTAssertEqual(try library.vault.syncDecisionsEnding(joining: next.libraryID), 3, message)
            if begins {
                try rejoin(library, next.libraryID)
            } else {
                try library.store.writeSyncTables { try $0.deleteState(.binding) }
            }
            try becomeMember(library, of: next.libraryID)
            XCTAssertEqual(try library.vault.syncDecisionsEnding(), 0, message)
            try assertPublishedOnce(library, next, epoch: 1, message)
        }
    }

    /// Each decision counts once: a branch that this Mac built is the side of a conflict that counts already, and one that was
    /// withdrawn with its Mac is held instead. A group's hold and a newer format ask nothing.
    func testOnlyWhatThePersonDecidesCounts() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), vault = library.vault
        func assertEnding(_ count: Int, _ message: String, line: UInt = #line) throws {
            XCTAssertEqual(try vault.syncDecisionsEnding(), count, message, line: line)
            XCTAssertEqual(try vault.syncConflicts().count + vault.syncHolds().count + vault.syncCollisions().count, count, message, line: line)
        }
        _ = try ownBranchConflict(library, macs, "SYNTHETIC-OWN-BRANCH")
        try assertEnding(1, "a conflict whose own side is on a branch")
        let own = try conflict(library), original = try remoteCredential(library, macs, "SYNTHETIC-BRANCHED").item.version.itemID
        let branch = try macs.item("C", Macs.id("branch"), ["C": 1], kind: .branch, origin: original,
                                   content: Macs.credential("SYNTHETIC-BRANCHED", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try assertEnding(2, "another Mac's branch")

        let team = try group(macs, "C", Macs.id("team"), ["C": 2], "SYNTHETIC-TEAM")
        try await macs.remove("C", by: "A")
        let context = try macs.context(excluded: vault.syncHeldDigests(), here: "Here")
        XCTAssertEqual(try vault.withdrawSyncVersions(context: context).count, 1)
        try assertEnding(2, "a withdrawn branch")
        XCTAssertEqual(try receive(library, macs, team), [.held])
        XCTAssertEqual(try receive(library, macs, macs.item("B", Macs.id("newer"), ["B": 9], content: Data("synthetic".utf8), contentFormat: 9)),
                       [.newer])
        try assertEnding(2, "what asks nothing")

        try resolve(library, own, .keepThisMacs)
        try assertEnding(1, "a decided conflict")
        func decide(_ choice: SyncHoldChoice) throws {
            try vault.decideSyncHold(XCTUnwrap(vault.syncHolds().first), choice: choice, renameSuffix: { "(\($0))" }, using: .allow)
        }
        try decide(.discard)
        try assertEnding(0, "a decided hold")

        // B's version is kept over a change of this Mac's, which goes on a branch.
        let (edited, id) = try remoteCredential(library, macs, "SYNTHETIC-EDITED")
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-EDITED", value: "synthetic-local"), using: .allow)
        let late = try macs.item("B", edited.version.itemID, ["B": 2], content: Macs.credential("SYNTHETIC-EDITED", value: "synthetic-late"))
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, late), [.held])
        try decide(.keep)
        try build(library, macs)
        try assertEnding(1, "this Mac's change, on a branch that waits")
    }

    /// B's deletion met an edit here, so the credential went into the Recycle Bin and waits there for the person. Only the
    /// conflict keeps it from the purge.
    func testACredentialWhoseConflictEndsGetsThirtyMoreDays() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeMember(now: clock.now)
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-UNDECIDED")
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-UNDECIDED", value: "synthetic-local"), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: nil)), [.conflict])
        XCTAssertEqual(try vault.listRecycledTextCredentials().map(\.id), [id])
        try advance(clock, library, by: 40 * day)
        func purge() throws -> [String] { try vault.purgeExpiredRecycledCredentials(afterFetchUnder: library.fetchPermit) }
        XCTAssertEqual(try purge(), [], "the conflict is open")

        try rejoin(library, macs.libraryID)
        try becomeMember(library, of: macs.libraryID)
        XCTAssertEqual(try purge(), [])
        try advance(clock, library, by: 30 * day - 60)
        XCTAssertEqual(try purge(), [])
        try advance(clock, library, by: 120)
        XCTAssertEqual(try purge(), [id])
    }

    /// What B could read stays listed as it was when this Mac became a member of another library.
    func testAnEntryOfAnEarlierLibraryKeepsWhatItShowed() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let vault = library.vault
        let names = ["SYNTHETIC-REPLACED", "SYNTHETIC-STILL", "SYNTHETIC-BROKEN"]
        for name in names { _ = try remoteCredential(library, macs, name) }
        try await macs.remove("C", by: "A")
        try await macs.remove("B", by: "A")
        // A took them over, so nothing is withdrawn, and saved one under another name with another value.
        for (name, value) in [("SYNTHETIC-RENAMED", "synthetic-next"), ("SYNTHETIC-STILL", "synthetic-value"),
                              ("SYNTHETIC-BROKEN", "synthetic-next")] {
            let item = Macs.id(name == "SYNTHETIC-RENAMED" ? "SYNTHETIC-REPLACED" : name)
            try vault.recordSyncExposures(macs.state.exposures)
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1, "B": 1], content: Macs.credential(name, value: value),
                                                                    firstEpoch: 3, wrapEpoch: 3)), [.applied])
        }
        try breakRow(library, "sync_records", "item_id", Macs.id("SYNTHETIC-BROKEN").rawValue)
        let removedB = try XCTUnwrap(macs.admissions["B"]), removedC = try XCTUnwrap(macs.admissions["C"])
        func shown() throws -> [String: Bool] {
            let departure = try XCTUnwrap(try vault.syncCredentialsToChange().first { $0.admission == removedB })
            return Dictionary(departure.entries.map { ($0.name, $0.replacementSaved) }) { first, _ in
                XCTFail("two entries of one name")
                return first
            }
        }
        var expected = ["SYNTHETIC-RENAMED": true, "SYNTHETIC-STILL": false, "SYNTHETIC-BROKEN": false]
        XCTAssertEqual(try shown(), expected)

        // In the send queue, one version that a send had and the one that replaced it.
        let own = try library.create("SYNTHETIC-OWN", .ask)
        XCTAssertEqual(try build(library, macs).count, 1)
        let sends = try vault.syncSendQueue(as: XCTUnwrap(macs.admissions["Here"]), under: 1)
        XCTAssertEqual(try vault.handOverSyncVersions(sends, under: 1).count, 1)
        _ = try vault.updateTextCredential(id: own, .init(name: "SYNTHETIC-OWN", value: "synthetic-next"), using: .allow)
        XCTAssertEqual(try build(library, macs).count, 1)
        expected["SYNTHETIC-OWN"] = false
        XCTAssertEqual(try shown(), expected)
        try breakRow(library, "sync_exposures", "entry_id", removedC.rawValue)

        // The other library lost a Mac too, at an epoch that the versions left here have as well.
        let next = try Macs(libraryID: .random())
        try await next.found("Here", adding: ["D"])
        try await next.remove("D", by: "Here")
        try rejoin(library, next.libraryID)
        try vault.recordSyncExposures(next.state.exposures)
        try becomeMember(library, of: next.libraryID)
        try library.store.writeSyncTables { XCTAssertEqual(try $0.delete(.exposures, where: ["entry_id": removedC.rawValue]), 1) }
        XCTAssertEqual(try shown(), expected)
        let before = try library.store.readSyncTables { try $0.exposure(removedB) }

        // Changed and sent here, below the epoch at which B was removed from the earlier library.
        let id = try XCTUnwrap(try vault.listTextCredentials().first { $0.name == "SYNTHETIC-STILL" }).id
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-ELSEWHERE", value: "synthetic-elsewhere"), using: .allow)
        for version in try build(library, next, libraryID: next.libraryID) {
            XCTAssertTrue(try vault.confirmSyncVersion(itemID: version.itemID, digest: version.digest, wrapEpoch: 1,
                                                       systemFields: nil, permit: next.permit))
        }
        XCTAssertEqual(try library.store.readSyncTables { try $0.exposure(removedB) }, before)
        XCTAssertEqual(try shown(), expected)
        let removedD = try XCTUnwrap(try vault.syncCredentialsToChange().first { $0.admission == next.admissions["D"] })
        XCTAssertEqual(Set(removedD.entries.map(\.name)), ["SYNTHETIC-RENAMED", "SYNTHETIC-ELSEWHERE", "SYNTHETIC-BROKEN", "SYNTHETIC-OWN"],
                       "what this library had when it was sent, and nothing from the earlier one")
        XCTAssertEqual(removedD.entries.count, 4)
    }

    /// The digests of a plan that was given up are not for the next binding.
    func testANewBindingForgetsAPlan() throws {
        let library = try makeLibrary()
        try library.store.writeSyncTables { try $0.setState(.pendingPlan, Data("synthetic".utf8)) }
        _ = try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
        XCTAssertNil(try library.store.readSyncTables { try $0.state(.pendingPlan) })
    }
}
