import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import XCTest
@testable import AskKeyVault

/// Tombstones, the recycle clock, the deletion marker and the purge's tombstone
/// (credential-sync spec → Receiving → Tombstones and recycling; Local storage → Recycle clock,
/// Purge): real signed versions applied to a temporary library on a manual clock, checked
/// through the Recycle Bin, the purge, the Broker's own authorization and the stored rows.
final class SyncTombstoneTests: SyncApplyTestCase {
    private typealias Macs = SyncApplyMacs
    private let item = SyncApplyMacs.id("item")
    private let day: TimeInterval = 24 * 60 * 60

    func testARemoteTombstoneIsPurgedThirtyDaysAfterThisMacAppliedItAndKeepsItsMarker() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeSyncLibrary(now: clock.now)
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-GONE")))
        let id = try credentialID(library, item)
        try advance(clock, library, by: day)
        let applied = clock.now()
        let tombstone = try macs.item("B", item, ["B": 2], content: nil)
        XCTAssertEqual(try apply(library, macs, tombstone), [.applied])
        XCTAssertEqual(try recycledIDs(library), [id])
        XCTAssertEqual(try clockRow(library, id), sharedDateFormatter.string(from: applied))
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-GONE"), .unavailable)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [], "the item already holds a tombstone")

        try advance(clock, library, by: 30 * day - 60)
        XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(), [])
        try advance(clock, library, by: 120)
        XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(), [id])
        let kept = try XCTUnwrap(try record(library, item))
        XCTAssertEqual(kept.credentialID, id, "the mapping is kept")
        XCTAssertEqual(kept.payload.deleted, true)
        XCTAssertNil(try clockRow(library, id))
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])
        XCTAssertEqual(try apply(library, macs, tombstone), [.ignored])

        // A tombstone for an item this Mac never had keeps the marker with no copy.
        let unknown = SyncApplyMacs.id("unknown")
        XCTAssertEqual(try apply(library, macs, try macs.item("C", unknown, ["C": 1], content: nil)), [.applied])
        XCTAssertEqual(try record(library, unknown)?.payload.deleted, true)
        XCTAssertNil(try record(library, unknown)?.credentialID)
        XCTAssertEqual(try recycledIDs(library), [])
    }

    func testDeletingABoundCredentialForGoodOwesATombstoneUntilItsItemHoldsOne() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeSyncLibrary(now: clock.now)
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-PERMANENT")))
        let id = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [], "a recycle is a version, not a deletion")
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [item])
        XCTAssertEqual(try record(library, item)?.credentialID, id, "the mapping is kept")
        XCTAssertEqual(try apply(library, macs, try macs.item("B", item, ["B": 2], content: nil)), [.applied])
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])

        let purged = SyncApplyMacs.id("purged")
        try apply(library, macs, try macs.item("B", purged, ["B": 1], content: Macs.credential("SYNTHETIC-PURGED")))
        let purgedID = try credentialID(library, purged)
        let local = try library.create("SYNTHETIC-LOCAL", .ask)
        try library.vault.deleteTextCredential(id: purgedID, using: .allow)
        try library.vault.deleteTextCredential(id: local, using: .allow)
        try advance(clock, library, by: 30 * day + 60)
        XCTAssertEqual(Set(try library.vault.purgeExpiredRecycledCredentials()), [purgedID, local])
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [purged], "a credential bound to no item owes nothing")
        XCTAssertEqual(try record(library, purged)?.payload.deleted, true)
    }

    func testRestoringACredentialWhoseItemHoldsATombstoneCreatesANewItem() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", item, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-BACK", permission: .allowed)))
        let id = try credentialID(library, item)
        try apply(library, macs, try macs.item("B", item, ["B": 2], content: nil))
        try library.vault.restoreRecycledTextCredential(id: id, using: .allow)

        XCTAssertNil(try stored(library, id).deletedAt)
        XCTAssertNil(try clockRow(library, id), "a restore ends the clock")
        let deleted = try XCTUnwrap(try record(library, item))
        XCTAssertNil(deleted.credentialID, "the deleted item keeps its tombstone without the credential")
        XCTAssertEqual(deleted.payload.deleted, true)
        let bound = try XCTUnwrap(try library.boundRecords().first { $0.credentialID == id })
        XCTAssertNotEqual(bound.itemID, item)
        XCTAssertNil(bound.payload.applied, "a new item, as a credential created here")
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .allowed, synced: .ask))
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-BACK"), .allowed)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])

        // A version of the deleted item now meets the restored credential's name.
        XCTAssertEqual(try apply(library, macs, try macs.item("B", item, ["B": 3],
                                                               content: Macs.credential("SYNTHETIC-BACK"))), [.collision])

        // A remote recycle is a version, so a restore keeps its item.
        let recycled = SyncApplyMacs.id("recycled")
        try apply(library, macs, try macs.item("B", recycled, ["B": 1], content: Macs.credential("SYNTHETIC-RECYCLED")))
        let recycledID = try credentialID(library, recycled)
        try apply(library, macs, try macs.item("B", recycled, ["B": 2], content: Macs.credential(
            "SYNTHETIC-RECYCLED", deletedAt: Date(timeIntervalSince1970: 1_800_000_200))))
        try library.vault.restoreRecycledTextCredential(id: recycledID, using: .allow)
        XCTAssertEqual(try record(library, recycled)?.credentialID, recycledID)
    }

    func testARestoreWhileADeletionIsInConflictIsRefused() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-CONFLICT")))
        let id = try credentialID(library, item)
        try apply(library, macs, try macs.item("B", item, ["B": 2], content: nil))
        XCTAssertEqual(try apply(library, macs, try macs.item("C", item, ["B": 1, "C": 1],
                                                               content: Macs.credential("SYNTHETIC-CONFLICT"))), [.conflict])
        assertRefused(try library.vault.restoreRecycledTextCredential(id: id, using: .allow), "delete versus edit")
        XCTAssertEqual(try record(library, item)?.credentialID, id)
    }

    func testARemoteRecycleRestoreThenALocalOrRemoteRecycleStartsANewEpisode() async throws {
        for remoteAgain in [false, true] {
            let clock = ManualDeviceClock()
            let start = clock.now()
            let (library, macs) = try await makeSyncLibrary(now: clock.now)
            try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-EPISODE")))
            let id = try credentialID(library, item)
            try advance(clock, library, by: day)
            try apply(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential(
                "SYNTHETIC-EPISODE", deletedAt: Date(timeIntervalSince1970: 1_700_000_000))))
            XCTAssertEqual(try clockRow(library, id), sharedDateFormatter.string(from: clock.now()))

            try advance(clock, library, by: 10 * day)
            try library.vault.restoreRecycledTextCredential(id: id, using: .allow)
            XCTAssertNil(try clockRow(library, id))

            try advance(clock, library, by: 5 * day)
            let recycledAgain = clock.now()
            if remoteAgain {
                try apply(library, macs, try macs.item("B", item, ["B": 3], content: Macs.credential(
                    "SYNTHETIC-EPISODE", deletedAt: Date(timeIntervalSince1970: 1_700_000_000))))
                XCTAssertEqual(try clockRow(library, id), sharedDateFormatter.string(from: recycledAgain))
            } else {
                try library.vault.deleteTextCredential(id: id, using: .allow)
                XCTAssertNil(try clockRow(library, id), "a local recycle times itself by its deleted time")
                XCTAssertEqual(try stored(library, id).deletedAt, sharedDateFormatter.string(from: recycledAgain))
            }

            try advance(clock, library, by: start.addingTimeInterval(31 * day + 60).timeIntervalSince(clock.now()))
            XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(), [], "the first episode ended")
            try advance(clock, library, by: recycledAgain.addingTimeInterval(30 * day + 60).timeIntervalSince(clock.now()))
            XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(), [id], "\(remoteAgain)")
            XCTAssertEqual(try library.vault.syncTombstonesOwed(), [item])
        }
    }

    // MARK: Helpers

    /// Moves the manual clock, then opens the management session again, which a long move ends.
    private func advance(_ clock: ManualDeviceClock, _ library: SyncPermissionLibrary, by interval: TimeInterval) throws {
        clock.advance(by: interval)
        try library.vault.beginManagementSession(using: .allow)
    }

    private func clockRow(_ library: SyncPermissionLibrary, _ id: String) throws -> String? {
        try library.store.readSyncTables { try $0.recycleClock(credentialID: id) }
    }

    private func recycledIDs(_ library: SyncPermissionLibrary) throws -> [String] {
        try library.vault.listRecycledTextCredentials().map(\.id)
    }
}
