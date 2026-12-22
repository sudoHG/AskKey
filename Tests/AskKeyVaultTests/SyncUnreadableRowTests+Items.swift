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

    private func rename(_ library: SyncPermissionLibrary, _ table: String, to name: String) throws {
        try library.store.db.write { try $0.execute(sql: #"ALTER TABLE "\#(table)" RENAME TO "\#(name)""#) }
    }

    /// B's branch of A's credential, applied here.
    private func branch(_ library: SyncPermissionLibrary, _ macs: Macs, of name: String, _ content: Data) throws
        -> (original: SyncID, branch: SyncInboundItem, id: String) {
        let original = Macs.id(name)
        XCTAssertEqual(try receive(library, macs, try macs.item("A", original, ["A": 1], content: Macs.credential(name))), [.applied])
        let branch = try macs.item("B", Macs.id("branch of \(name)"), ["A": 1, "B": 1], kind: .branch, origin: original, content: content)
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        return (original, branch, try credentialID(library, original))
    }

    /// The original of B's branch does not open. B's removal withdraws the branch all the same, and leaves the
    /// restriction it put on the original.
    func testADepartureWithdrawsABranchWhoseOriginalDoesNotOpen() async throws {
        let (library, macs) = try await makeMember()
        let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-ORIGIN", Macs.credential(
            "SYNTHETIC-ORIGIN", value: "b", permission: .hidden))
        try breakItem(library, original)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try record(library, branch.version.itemID)?.payload.withdrawn, true)
        XCTAssertEqual(try library.vault.syncHeldDigests(), [branch.version.digest])
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.vault.syncUnreadableRecords(), [SyncUnreadableRecord(itemID: original, credentialID: id)])
    }

    /// The original opens, but the version of it that this Mac built, which might cover B's branch, does not. The branch is
    /// withdrawn as one that nothing covers.
    func testADepartureWithdrawsABranchBesideABuiltVersionThatDoesNotOpen() async throws {
        let (library, macs) = try await makeMember()
        let (original, branch, id) = try branch(library, macs, of: "SYNTHETIC-BUILT", Macs.credential("SYNTHETIC-BUILT", value: "b"))
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs).map(\.itemID), [original])
        try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(original).text)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try record(library, branch.version.itemID)?.payload.withdrawn, true)
        XCTAssertEqual(try library.vault.syncHeldDigests(), [branch.version.digest])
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
    /// only the original's says so, and a later version of the original loosens neither.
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
                try breakItem(library, branch.version.itemID)
            } else {
                let cleanup = try macs.item("A", branch.version.itemID, ["A": 2, "B": 1], kind: .branch, origin: original,
                                            resolves: [Macs.digest("one"), branch.version.digest], content: nil)
                XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
            }
            let next = try macs.item("A", original, ["A": 3], content: Macs.credential("SYNTHETIC-LIMITS", value: "synthetic-next"))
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
    /// both.
    func testADamagedConflictStopsNoOtherBuild() async throws {
        let (library, macs) = try await makeMember()
        let (broken, _, brokenID) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-BROKEN")
        let (remote, _, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        for credential in [brokenID, id] { try library.vault.updateCredentialPermission(id: credential, permission: .hidden, using: .allow) }
        try breakItem(library, broken.version.itemID)
        XCTAssertThrowsError(try build(library, macs)) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_records"))
        }
        XCTAssertEqual(try library.vault.syncSendsDue().map { try $0.version().originID }, [remote.version.itemID])
        XCTAssertEqual(try library.vault.syncUnreadableRecords(), [SyncUnreadableRecord(itemID: broken.version.itemID,
                                                                                        credentialID: brokenID)])
    }

    /// Only a row that does not open is passed over. A storage that fails ends the step with its own error.
    func testAStorageErrorIsNoUnreadableRow() async throws {
        let (library, macs) = try await makeMember()
        let (remote, _) = try remoteCredential(library, macs, "SYNTHETIC-STORAGE")
        try await macs.remove("B", by: "A")
        try rename(library, "sync_records", to: "synthetic")
        XCTAssertThrowsError(try withdraw(library, macs)) { XCTAssertFalse($0 is SyncStorageError, "\($0)") }
        XCTAssertThrowsError(try library.vault.syncUnreadableRecords()) { XCTAssertFalse($0 is SyncStorageError, "\($0)") }
        try rename(library, "synthetic", to: "sync_records")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds().map(\.itemID), [remote.version.itemID])
    }
}
