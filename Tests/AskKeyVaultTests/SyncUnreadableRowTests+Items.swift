import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// A `sync_records` row that no longer opens, as it meets the rows beside it: its branch, its original, a group of its
/// name, and the credentials to change it is listed under.
extension SyncUnreadableRowTests {
    private func breakItem(_ library: SyncPermissionLibrary, _ item: SyncID) throws {
        try breakRow(library, "sync_records", "item_id", item.rawValue)
    }

    private func execute(_ library: SyncPermissionLibrary, _ sql: String) throws {
        try library.store.db.write { try $0.execute(sql: sql) }
    }

    /// B's branch of A's credential, applied here.
    private func branch(_ library: SyncPermissionLibrary, _ macs: Macs, of name: String, _ content: Data) throws
        -> (original: SyncItemVersion, branch: SyncItemVersion, id: String) {
        let original = try macs.item("A", Macs.id(name), ["A": 1], content: Macs.credential(name)), item = original.version.itemID
        XCTAssertEqual(try receive(library, macs, original), [.applied])
        let branch = try macs.item("B", Macs.id("branch of \(name)"), ["A": 1, "B": 1], kind: .branch, origin: item, content: content)
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        return (original.version, branch.version, try credentialID(library, item))
    }

    /// The original of B's branch does not open. B's removal withdraws the branch all the same, and leaves the
    /// restriction it put on the original.
    func testADepartureWithdrawsABranchWhoseOriginalDoesNotOpen() async throws {
        let (library, macs) = try await makeMember()
        let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-ORIGIN", Macs.credential(
            "SYNTHETIC-ORIGIN", value: "b", permission: .hidden))
        try breakItem(library, original.itemID)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try record(library, branch.itemID)?.payload.withdrawn, true)
        XCTAssertEqual(try library.vault.syncHeldDigests(), [branch.digest])
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.vault.syncUnreadableRecords(), [SyncUnreadableRecord(itemID: original.itemID, credentialID: id)])
    }

    /// The held row of a branch that a departure withdrew does not open. The next withdrawal holds the branch anew, whether
    /// or not it has arrived again, and the person can decide it.
    func testAWithdrawnBranchWhoseHeldRowDoesNotOpenIsHeldAnew() async throws {
        for arrives in [false, true] {
            let (library, macs) = try await makeMember()
            let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-HELD", Macs.credential("SYNTHETIC-HELD", value: "b"))
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            let holds = try library.vault.syncHolds()
            XCTAssertEqual(holds.map(\.digest), [branch.digest])
            try breakRow(library, "sync_held", "digest", branch.digest.rawValue)
            XCTAssertEqual(try library.vault.syncHolds(), SyncDecisionList(missingCount: 1))
            if arrives { try receive(library, macs, arrival(branch)) }
            try withdraw(library, macs)
            XCTAssertEqual(try library.vault.syncHolds(), holds)
            XCTAssertEqual(try withdraw(library, macs), [], "a held row that opens is not written again")
            try library.vault.decideSyncHolds([try XCTUnwrap(holds.first)], choice: .discard,
                                              renameSuffix: { _, number in "\(number)" }, using: .allow)
            // Decided, it is not asked about again.
            try withdraw(library, macs)
            XCTAssertEqual(try library.vault.syncHolds(), [])
            XCTAssertEqual(try value(library, id), "synthetic-value", "\(original.itemID)")
        }
    }

    /// A branch that this Mac built, for its side of a conflict or from a change that a Keep set aside, does not open before
    /// CloudKit has it. Only its original waits: another item is built, and is written again after a choice.
    func testABuiltBranchThatDoesNotOpenStopsOnlyItsOriginal() async throws {
        for isKept in [false, true] {
            let (library, macs) = try await makeMember(), admission = try XCTUnwrap(macs.admissions["Here"])
            let (other, otherID) = try remoteCredential(library, macs, "SYNTHETIC-OTHER")
            func edit(_ value: String) throws {
                _ = try library.vault.updateTextCredential(id: otherID, .init(name: "SYNTHETIC-OTHER", value: value), using: .allow)
            }
            try edit("synthetic-here")
            try send(library, macs)
            let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-ORIGIN"), origin = remote.version.itemID
            _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-ORIGIN", value: "synthetic-here"), using: .allow)
            let theirs = try macs.item("B", origin, ["B": 2], content: Macs.credential("SYNTHETIC-ORIGIN", value: "synthetic-b"))
            if isKept {
                try await macs.remove("B", by: "A")
                XCTAssertEqual(try receive(library, macs, theirs), [.held])
                let hold = try XCTUnwrap(library.vault.syncHolds().first { $0.digest == theirs.version.digest })
                try library.vault.decideSyncHolds([hold], choice: .keep, renameSuffix: { _, number in "\(number)" },
                                                  using: .allow)
            } else {
                XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
            }
            let built = try build(library, macs), branch = try XCTUnwrap(built.first { $0.kind == .branch })
            XCTAssertEqual(branch.originID, origin)
            try confirm(library, built.filter { $0.kind != .branch })
            XCTAssertEqual(try record(library, branch.itemID)?.payload.createdHere, isKept ? nil : true)
            try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(branch.itemID).text)

            let isOpen = try library.store.readSyncTables { try $0.hasOpenDecision(XCTUnwrap($0.itemRecord(origin))) }
            XCTAssertTrue(isOpen, "kept: \(isKept)")
            try library.store.writeSyncTables { try $0.queueVersionsAgain(by: admission, above: 0) }
            XCTAssertEqual(try intents(library).map(\.credentialID), [otherID], "kept: \(isKept)")
            try edit("synthetic-later")
            _ = try? build(library, macs)
            XCTAssertEqual(try library.vault.syncSendsDue().map { try $0.version().itemID }, [other.version.itemID], "kept: \(isKept)")
        }
    }

    /// The original opens, but the version of it that this Mac built, which might cover B's branch, does not. The branch is
    /// withdrawn as one that nothing covers.
    func testADepartureWithdrawsABranchBesideABuiltVersionThatDoesNotOpen() async throws {
        let (library, macs) = try await makeMember()
        let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-BUILT", Macs.credential("SYNTHETIC-BUILT", value: "b"))
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs).map(\.itemID), [original.itemID])
        try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(original.itemID).text)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try record(library, branch.itemID)?.payload.withdrawn, true)
        XCTAssertEqual(try library.vault.syncHeldDigests(), [branch.digest])
        XCTAssertEqual(try library.row(id), .hidden)
    }

    /// This Mac's own branch on a credential whose other side is B's does not open. B's removal withdraws B's side, and
    /// the credential keeps the limits it has.
    func testADepartureWithdrawsASideBesideAnOwnBranchThatDoesNotOpen() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, branch, id) = try ownBranchConflict(library, macs, "SYNTHETIC-OWN-BRANCH")
        try breakItem(library, branch.itemID)
        let before = try stored(library, id)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHeldDigests(), [remote.version.digest, other.version.digest])
        XCTAssertEqual(try library.row(id), .hidden)
        let after = try stored(library, id)
        XCTAssertEqual(after.deletedAt, before.deletedAt)
        XCTAssertEqual(after.expiresAt, before.expiresAt)
    }

    /// An open branch put its original in the Recycle Bin, and a shorter expiry on it. Once the branch's row does not open,
    /// only the original's says so, and a later version of the original loosens neither. The damaged branch of another
    /// credential keeps nothing: a resolution that closes the branch lifts both.
    func testABranchThatDoesNotOpenKeepsItsLimitsOnTheOriginal() async throws {
        let expiry = Date(timeIntervalSince1970: 4_000_000_000), deletion = Date(timeIntervalSince1970: 1_800_000_200)
        for breaks in [true, false] {
            let (library, macs) = try await makeMember()
            let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-LIMITS", Macs.credential(
                "SYNTHETIC-LIMITS", value: "b", expiresAt: expiry, deletedAt: deletion))
            let before = try stored(library, id)
            XCTAssertNotNil(before.deletedAt)
            XCTAssertNotNil(before.expiresAt)
            if breaks {
                try breakItem(library, branch.itemID)
            } else {
                let other = try self.branch(library, macs, of: "SYNTHETIC-OTHER", Macs.credential("SYNTHETIC-OTHER", value: "b"))
                try breakItem(library, other.branch.itemID)
            }
            let next = try macs.item("A", original.itemID, breaks ? ["A": 3] : ["A": 3, "B": 1],
                                     resolves: breaks ? [] : [original.digest, branch.digest],
                                     content: Macs.credential("SYNTHETIC-LIMITS", value: "synthetic-next"))
            XCTAssertEqual(try receive(library, macs, next), [.applied])
            let after = try stored(library, id)
            XCTAssertEqual(after.deletedAt, breaks ? before.deletedAt : nil)
            XCTAssertEqual(after.expiresAt, breaks ? before.expiresAt : nil)
        }
    }

    /// A damaged item was listed for the removed Mac before it was damaged. It stays listed under its credential, by its
    /// stored name, and the list opens.
    func testADamagedItemStaysAmongTheCredentialsToChange() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LISTED")
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        let before = try library.vault.syncCredentialsToChange()
        XCTAssertEqual(before.flatMap(\.entries).map(\.credentialID), [id])
        try breakItem(library, remote.version.itemID)
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncCredentialsToChange(), before)
    }

    /// A held version of a damaged item is still recorded for a departure that could read it.
    func testAHeldVersionOfADamagedItemIsRecorded() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let (remote, _) = try remoteCredential(library, macs, "SYNTHETIC-HELD")
        let item = remote.version.itemID
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds().map(\.itemID), [item])
        try breakItem(library, item)
        try await macs.remove("C", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try exposedValues(library, macs, "C", item), [SyncTables.fingerprint(.text("synthetic-value"))])
    }

    /// A group that does not open holds its own name back no longer, and stops no other group's change.
    func testAGroupThatDoesNotOpenStopsNoOtherGroup() async throws {
        let (library, macs) = try await makeMember()
        let damaged = Macs.id("damaged"), other = Macs.id("other")
        XCTAssertEqual(try receive(library, macs, try group(macs, "A", damaged, ["A": 1], "SYNTHETIC-DAMAGED"),
                                   try group(macs, "B", other, ["B": 1], "SYNTHETIC-OTHER")), [.applied, .applied])
        try breakItem(library, damaged)
        XCTAssertEqual(try receive(library, macs, try group(macs, "B", other, ["B": 2], "SYNTHETIC-RENAMED")), [.applied])
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-DAMAGED", "SYNTHETIC-RENAMED"])
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-DAMAGED"])
    }

    /// The build of a damaged item's conflict fails and is reported; another credential's goes on, a Hide outstanding on
    /// both and a damaged group beside them.
    func testADamagedConflictStopsNoOtherBuild() async throws {
        let (library, macs) = try await makeMember()
        let (broken, _, brokenID) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-BROKEN")
        let (remote, _, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        let team = try group(macs, "B", Macs.id("team"), ["B": 1], "SYNTHETIC-TEAM")
        XCTAssertEqual(try receive(library, macs, team), [.applied])
        try breakItem(library, team.version.itemID)
        for credential in [brokenID, id] { try library.vault.updateCredentialPermission(id: credential, permission: .hidden, using: .allow) }
        try breakItem(library, broken.version.itemID)
        XCTAssertThrowsError(try build(library, macs)) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_records"))
        }
        XCTAssertEqual(try library.vault.syncSendsDue().map { try $0.version().originID }, [remote.version.itemID])
        let named: Set<String?> = [brokenID, nil]
        XCTAssertEqual(Set(try library.vault.syncUnreadableRecords().map(\.credentialID)), named)
    }

    /// Only a row that does not open is passed over. A storage that fails ends the step with its own error.
    func testAStorageErrorIsNoUnreadableRow() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _) = try remoteCredential(library, macs, "SYNTHETIC-STORAGE")
        try await macs.remove("B", by: "A")
        try execute(library, #"ALTER TABLE "sync_records" RENAME TO "synthetic""#)
        XCTAssertThrowsError(try withdraw(library, macs)) { XCTAssertFalse($0 is SyncStorageError, "\($0)") }
        XCTAssertThrowsError(try library.vault.syncUnreadableRecords()) { XCTAssertFalse($0 is SyncStorageError, "\($0)") }
        try execute(library, #"ALTER TABLE "synthetic" RENAME TO "sync_records""#)
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds().map(\.itemID), [remote.version.itemID])
    }

    /// Nor is a write that fails in a step that goes on without an unreadable row: the original's limits cannot be
    /// written, so nothing of the withdrawal is.
    func testAFailedWriteIsNoUnreadableRow() async throws {
        let (library, macs) = try await makeMember()
        let (_, branch, id) = try branch(library, macs, of: "SYNTHETIC-WRITE", Macs.credential(
            "SYNTHETIC-WRITE", value: "b", expiresAt: Date(timeIntervalSince1970: 4_000_000_000)))
        try await macs.remove("B", by: "A")
        try execute(library, """
            CREATE TRIGGER "synthetic" BEFORE UPDATE ON "credentials" WHEN NEW."expires_at" IS NOT OLD."expires_at"
            BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        XCTAssertThrowsError(try withdraw(library, macs))
        XCTAssertNil(try record(library, branch.itemID)?.payload.withdrawn)
        XCTAssertNotNil(try stored(library, id).expiresAt)
        try execute(library, #"DROP TRIGGER "synthetic""#)
        try withdraw(library, macs)
        XCTAssertEqual(try record(library, branch.itemID)?.payload.withdrawn, true)
        XCTAssertNil(try stored(library, id).expiresAt)
    }
}
