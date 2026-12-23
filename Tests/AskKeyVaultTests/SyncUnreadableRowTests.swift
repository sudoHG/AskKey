import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// One sealed row that no longer opens stops only what it belongs to (#467 Astra R1-3 = Fable R1-4, Astra R1-4), and
/// what a retired branch exposed is recorded (#467 Astra R2-2). Synthetic values only.
final class SyncUnreadableRowTests: SyncConflictTestCase {
    /// C's `sync_exposures` row does not open. B's removal still withdraws, an arrival still applies and a version
    /// built here is still confirmed, each recorded against B; the list refuses the row, which stays as it is.
    func testAnUnreadableExposureRowStopsNoWithdrawalApplyOrConfirmation() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let (removed, id) = try remoteCredential(library, macs, "SYNTHETIC-EXPOSED")
        let shared = Macs.id("shared")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", shared, ["A": 1], content: Macs.credential("SYNTHETIC-SHARED"))),
                       [.applied])
        try await macs.remove("C", by: "A")
        try withdraw(library, macs)
        let broken = try XCTUnwrap(macs.admissions["C"])
        try breakRow(library, "sync_exposures", "entry_id", broken.rawValue)

        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.state(id).reasons.map(\.kind), [.withdrawn], "B's version")
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [removed.version.digest])
        let next = try macs.item("A", shared, ["A": 2], content: Macs.credential("SYNTHETIC-SHARED", value: "synthetic-applied"))
        XCTAssertEqual(try receive(library, macs, next), [.applied])
        let sharedID = try credentialID(library, shared)
        _ = try library.vault.updateTextCredential(id: sharedID, .init(name: "SYNTHETIC-SHARED", value: "synthetic-confirmed"),
                                                   using: .allow)
        XCTAssertEqual(try send(library, macs).map(\.itemID), [shared])

        XCTAssertEqual(try exposedValues(library, macs, "B", shared), ["synthetic-value", "synthetic-applied", "synthetic-confirmed"]
            .map { SyncTables.fingerprint(.text($0)) })
        XCTAssertThrowsError(try library.vault.syncCredentialsToChange()) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_exposures"))
        }
    }

    /// The pending intent of a credential in conflict does not open. Its own build fails and is reported; the others
    /// build: a branch for another conflict, a plain change, and a local-only mark. What was built is due.
    func testAnUnreadableIntentStopsOnlyItsOwnItem() async throws {
        let (library, macs) = try await makeMember()
        let (broken, _, brokenID) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-BROKEN")
        let (other, _, _) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        let (plain, plainID) = try remoteCredential(library, macs, "SYNTHETIC-PLAIN")
        _ = try library.vault.updateTextCredential(id: plainID, .init(name: "SYNTHETIC-PLAIN", value: "synthetic-next"), using: .allow)
        let (large, largeID) = try remoteCredential(library, macs, "SYNTHETIC-LARGE")
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: largeID, .init(name: "SYNTHETIC-LARGE", value: "synthetic-large",
                                                                      privateNotes: notes), using: .allow)
        XCTAssertEqual(try receive(library, macs, try macs.item("B", large.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-LARGE", value: "synthetic-b"))), [.conflict])
        // A Hide outstanding on it, so every scan for candidates meets the row.
        try library.vault.updateCredentialPermission(id: brokenID, permission: .hidden, using: .allow)
        try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(broken.version.itemID).text)

        XCTAssertThrowsError(try build(library, macs)) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_outbound"))
        }
        let due = try library.vault.syncSendsDue().map { try $0.version() }
        XCTAssertEqual(Set(due.map { $0.originID ?? $0.itemID }), [other.version.itemID, plain.version.itemID])
        XCTAssertEqual(due.count, 2)
        XCTAssertEqual(try library.state(largeID).reasons.map(\.isLocalOnly), [true])
        XCTAssertEqual(try record(library, broken.version.itemID)?.payload.conflicts?.count, 1, "untouched")
        XCTAssertNil(try record(library, broken.version.itemID)?.payload.ownBranch)
    }

    /// An unreadable intent on an item nothing else takes up is reported too, not passed over.
    func testAnUnreadableIntentIsReported() async throws {
        let (library, macs) = try await makeMember()
        let (broken, id) = try remoteCredential(library, macs, "SYNTHETIC-BROKEN")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-BROKEN", value: "synthetic-next"), using: .allow)
        try breakRow(library, "sync_outbound", "record_name", SyncRecordName.item(broken.version.itemID).text)
        XCTAssertThrowsError(try build(library, macs)) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_outbound"))
        }
        XCTAssertEqual(try library.vault.syncSendsDue(), [])
    }

    /// A stored append shares the queue under its statement's name (`ChainStorage.swift`). It is no item's row: a build
    /// passes it over and reports nothing, whether it opens or not.
    func testAStoredAppendIsNoItemsRow() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-BESIDE-AN-APPEND")
        let store = try library.store, bindingID = SyncID.random().rawValue, statement = macs.statements[0]
        try store.writeSyncTables { tables in
            var binding = try XCTUnwrap(tables.binding())
            binding.id = bindingID
            try tables.setState(.binding, binding.encoded())
        }
        let append = SyncPendingAppend(statement: statement.bytes, envelopes: nil, enrollmentTag: nil, recoveryEnvelope: nil)
        try library.vault.storeSyncAppend(append, binding: bindingID)
        for opens in [true, false] {
            if !opens { try breakRow(library, "sync_outbound", "record_name", statement.recordName.text) }
            _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-BESIDE-AN-APPEND",
                                                                     value: "synthetic-\(opens)"), using: .allow)
            XCTAssertEqual(try send(library, macs).map(\.itemID), [remote.version.itemID], "opens: \(opens)")
            XCTAssertEqual(try library.vault.syncSendsDue(), [], "opens: \(opens)")
            XCTAssertEqual(try store.readSyncTables { try $0.refusedOutboundItems() }, [], "opens: \(opens)")
            if opens { XCTAssertEqual(try store.readSyncTables { try $0.pendingAppend() }, append) }
        }
    }

    /// The pass before a build fails for one credential that is no candidate itself: the others still build, and the
    /// failure is thrown all the same.
    func testAFailureOfThePassBeforeABuildIsReported() async throws {
        let (library, macs) = try await makeMember()
        let (plain, plainID) = try remoteCredential(library, macs, "SYNTHETIC-PLAIN")
        _ = try library.vault.updateTextCredential(id: plainID, .init(name: "SYNTHETIC-PLAIN", value: "synthetic-next"), using: .allow)
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-UNKNOWN")
        let item = remote.version.itemID
        // Bound with no known version, as an adopted credential is before its first send, and with a conflict open.
        try library.store.writeSyncTables { tables in
            var record = try XCTUnwrap(tables.itemRecord(item))
            record.payload.conflicts = [SyncStoredVersion(remote)]
            record.payload.applied = nil
            try tables.save(record)
        }
        try tamper(library, id)
        XCTAssertThrowsError(try build(library, macs)) {
            XCTAssertEqual($0 as? CredentialRecordAuthenticationError, .invalidAuthentication)
        }
        XCTAssertEqual(try library.vault.syncSendsDue().map { try $0.version().itemID }, [plain.version.itemID])
        XCTAssertEqual(try intents(library), [], "nothing half recorded")
    }

    /// B's resolution, or its cleanup, names this Mac's branch, saved in CloudKit and never confirmed here. C, removed
    /// before, could read that branch, so its values are listed though the branch retires.
    func testABranchClosedByItsExactDigestIsListedForADepartureThatCouldReadIt() async throws {
        for cleanupFirst in [false, true] {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
            let (remote, other, _) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-NAMED-BRANCH")
            let item = remote.version.itemID
            try await macs.remove("C", by: "A")
            try withdraw(library, macs)
            let branch = try XCTUnwrap(try build(library, macs).first { $0.kind == .branch }, "built, its confirmation lost")
            XCTAssertFalse(try exposedValues(library, macs, "C", item).contains(SyncTables.fingerprint(.text("synthetic-local"))))
            let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-b")
            if cleanupFirst {
                XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
            } else {
                XCTAssertEqual(try receive(library, macs, resolution), [.applied])
            }
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
            XCTAssertTrue(try exposedValues(library, macs, "C", item).contains(SyncTables.fingerprint(.text("synthetic-local"))),
                          "cleanup first: \(cleanupFirst)")
        }
    }

    // MARK: Helpers

    func withdraw(_ library: SyncPermissionLibrary, _ macs: Macs) throws {
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here"))
    }

    /// The fingerprints recorded for the item's one component against the departure of `name`.
    func exposedValues(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String, _ item: SyncID) throws -> [Data] {
        let admission = try XCTUnwrap(macs.admissions[name])
        let payload = try library.store.readSyncTables { try $0.exposure(admission) }
        return payload?.entries.first { $0.itemID == item.rawValue }?.values ?? []
    }

    /// A credential whose own row no longer authenticates keeps no other from a freeze or a thaw.
    func testATamperedCredentialStopsNoFreeze() async throws {
        let (library, macs) = try await makeMember()
        let (_, tampered) = try remoteCredential(library, macs, "SYNTHETIC-TAMPERED")
        let (_, other) = try remoteCredential(library, macs, "SYNTHETIC-WHOLE", permission: .allowed)
        try tamper(library, tampered)
        for isFrozen in [true, false] {
            try library.vault.setSyncFreeze(isFrozen, libraryID: library.libraryID)
            XCTAssertEqual(try library.row(other), isFrozen ? .ask : .allowed)
        }
    }

    /// Changes the credential's row outside the app, so it no longer authenticates.
    private func tamper(_ library: SyncPermissionLibrary, _ id: String) throws {
        let store = try library.store
        try store.db.write { try $0.execute(sql: "UPDATE credentials SET updated_at = 'synthetic' WHERE id = ?", arguments: [id]) }
    }

    /// Flips a byte of the sealed payload, as damage on disk would, so the row no longer opens.
    func breakRow(_ library: SyncPermissionLibrary, _ table: String, _ column: String,
                          _ key: DatabaseValueConvertible) throws {
        let store = try library.store
        try store.db.write { db in
            var sealed = try XCTUnwrap(try Data.fetchOne(db, sql: "SELECT sealed FROM \(table) WHERE \(column) = ?", arguments: [key]))
            sealed[sealed.count - 1] ^= 1
            try db.execute(sql: "UPDATE \(table) SET sealed = ? WHERE \(column) = ?", arguments: [sealed, key])
            XCTAssertEqual(db.changesCount, 1)
        }
    }
}
