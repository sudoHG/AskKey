import AskKeyDevices
import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// Vault sync storage (credential-sync spec → Local storage) on real temporary
/// libraries with in-memory key stores and synthetic values only.
final class SyncStorageTests: XCTestCase {
    private var libraries: [AgentAccessPolicyLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    func makeLibrary() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        libraries.append(library)
        try library.vault.beginManagementSession(using: .allow)
        return library
    }

    private let itemID = Data(repeating: 0x11, count: 16)
    private let digest = Data(repeating: 0x22, count: 32)

    /// One synthetic row per table, its plaintext columns in declared order.
    private func sample(_ table: SyncTable) -> [DatabaseValueConvertible?] {
        switch table {
        case .state: return ["binding"]
        case .records: return [itemID, 1, "synthetic-credential"]
        case .inbound, .outbound: return [1, "i_synthetic"]
        case .held: return [itemID, digest, 2]
        case .chain: return [digest, 3, Data(repeating: 0x44, count: 32)]
        case .envelopes, .heads: return [digest]
        case .recycle: return ["synthetic-credential", "2026-12-01T00:00:00Z"]
        case .events: return [1]
        case .exposures: return [itemID]
        case .setAside: return ["h_synthetic"]
        }
    }

    func testNewLibraryIsCurrentWithEveryTableEmpty() throws {
        let library = try makeLibrary()
        let store = try library.store
        XCTAssertTrue(try library.vault.isSyncStorageAvailable)
        XCTAssertEqual(try store.db.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") },
                       CurrentLibraryAdoptionTests.currentIdentifiers)
        try store.readSyncTables { tables in
            for table in SyncTable.allCases { XCTAssertEqual(try tables.rows(table), [], table.rawValue) }
        }
    }

    func testEveryTableRoundTripsAndRefusesAChangedRow() throws {
        let store = try makeLibrary().store
        for table in SyncTable.allCases {
            let payload = Data("synthetic-\(table.rawValue)".utf8)
            try store.writeSyncTables { try $0.save(table, sample(table), payload: Data("old".utf8)) }
            try store.writeSyncTables { try $0.save(table, sample(table), payload: payload) }
            let expected = SyncStoredRow(columns: sample(table).map { $0?.databaseValue ?? .null }, payload: payload)
            XCTAssertEqual(try store.readSyncTables { try $0.rows(table) }, [expected], table.rawValue)

            let raw = try rawRow(store, table)
            var mutations = table.columns.map { column -> String in
                let name = column.name.quotedDatabaseIdentifier
                switch column.type {
                case .text: return "\(name) = \(name) || 'x'"
                case .integer: return "\(name) = \(name) + 1"
                case .blob: return "\(name) = zeroblob(length(\(name)))"
                }
            }
            mutations += table.columns.filter { $0.type == .blob }.map(\.name.quotedDatabaseIdentifier)
                .map { "\($0) = CAST(\($0) AS TEXT)" }
            for mutation in mutations {
                try store.db.write { try $0.execute(sql: "UPDATE \(table.rawValue.quotedDatabaseIdentifier) SET \(mutation)") }
                assertRefused(store, table, mutation)
                try replaceRaw(store, table, raw)
                XCTAssertEqual(try store.readSyncTables { try $0.rows(table) }, [expected])
            }
            guard case .blob(var sealed) = raw[raw.count - 1].storage else { return XCTFail("sealed is a blob") }
            sealed[sealed.count - 1] ^= 1
            try replaceRaw(store, table, raw.dropLast() + [sealed.databaseValue])
            assertRefused(store, table, "a changed tag")
            try replaceRaw(store, table, raw)
        }
        // A sealed value from another table with the same columns does not open.
        let inbound = try rawRow(store, .inbound), outbound = try rawRow(store, .outbound)
        try replaceRaw(store, .inbound, inbound.dropLast() + [outbound[outbound.count - 1]])
        assertRefused(store, .inbound, "a sealed value from sync_outbound")
    }

    func testRowsAreSealedUnderTheLocalTableKeyWithTheSpecifiedAssociatedData() throws {
        let first = try makeLibrary(), second = try makeLibrary()
        let credentialless: [DatabaseValueConvertible?] = [itemID, 3, nil]
        try first.store.writeSyncTables { try $0.save(.records, credentialless, payload: Data("synthetic-version".utf8)) }
        let raw = try rawRow(try first.store, .records)
        guard case .blob(let sealed) = raw[3].storage else { return XCTFail("sealed is a blob") }
        // S("local row") ‖ table ‖ 0x00, then item_id, kind as u64 and a NULL credential_id.
        var aad = Data("AskKey sync local row v1\0sync_records\0".utf8)
        aad += Data([1, 0, 0, 0, 16]) + itemID + Data([1, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 3]) + Data([0, 0, 0, 0, 0])
        let tableKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: try first.key, salt: Data(),
                                              info: Data("AskKey sync local table key v1\0".utf8), outputByteCount: 32)
        let opened = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: tableKey, authenticating: aad)
        XCTAssertEqual(opened, Data([1]) + Data("synthetic-version".utf8))
        XCTAssertEqual(try first.store.readSyncTables { try $0.row(.records, where: ["credential_id": nil])?.payload },
                       Data("synthetic-version".utf8))

        // The same row copied into a library with another vault key is refused.
        try replaceRaw(try second.store, .records, raw)
        XCTAssertThrowsError(try second.store.readSyncTables { try $0.rows(.records) }) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_records"))
        }
    }

    func testSequencesAppendInOrderAndEventsKeepTheNewest256() throws {
        let store = try makeLibrary().store
        try store.writeSyncTables { tables in
            XCTAssertEqual(try tables.append(.outbound, ["i_a"], payload: Data([1])), 1)
            XCTAssertEqual(try tables.append(.outbound, ["s_b"], payload: Data([2])), 2)
            try tables.delete(.outbound, where: ["sequence": 1])
            XCTAssertEqual(try tables.append(.outbound, ["tip"], payload: Data([3])), 3)
            for index in 0..<300 { try tables.append(.events, payload: Data("synthetic-\(index)".utf8)) }
        }
        try store.readSyncTables { tables in
            XCTAssertEqual(try tables.rows(.outbound).map(\.payload), [Data([2]), Data([3])])
            let events = try tables.rows(.events)
            XCTAssertEqual(events.count, SyncTables.eventCapacity)
            XCTAssertEqual(events.first?.payload, Data("synthetic-44".utf8))
            XCTAssertEqual(events.last?.columns, [300.databaseValue])
        }
    }

    func testCredentialMappingIsUniqueAndNeverSilentlyReplaced() throws {
        let store = try makeLibrary().store
        try store.writeSyncTables { try $0.save(.records, [itemID, 1, "synthetic-credential"], payload: Data([1])) }
        XCTAssertThrowsError(try store.writeSyncTables {
            try $0.save(.records, [Data(repeating: 0x33, count: 16), 1, "synthetic-credential"], payload: Data([2]))
        })
        try store.readSyncTables { tables in
            XCTAssertEqual(try tables.row(.records, where: ["credential_id": "synthetic-credential"])?.columns.first,
                           itemID.databaseValue)
            XCTAssertEqual(try tables.rows(.records).count, 1)
        }
    }

    func testPurgeFollowsTheRecycleClockAndReturnsThePurgedIDs() throws {
        let library = try makeLibrary()
        let vault = library.vault, store = try library.store, now = Date()
        let local = try vault.createTextCredential(.init(name: "SYNTHETIC-LOCAL", value: "synthetic"), using: .allow)
        let remote = try vault.createTextCredential(.init(name: "SYNTHETIC-REMOTE", value: "synthetic"), using: .allow)
        for id in [local.id, remote.id] { try vault.deleteTextCredential(id: id, using: .allow) }
        // A remote recycle applied 20 days after the version's own deletion time.
        try store.writeSyncTables { try $0.startRecycleClock(credentialID: remote.id, at: now.addingTimeInterval(20 * 86_400)) }

        XCTAssertEqual(try vault.purgeRecycledTextCredentials(olderThan: now.addingTimeInterval(31 * 86_400), using: .allow),
                       [local.id])
        XCTAssertEqual(try vault.listRecycledTextCredentials().map(\.id), [remote.id])
        XCTAssertEqual(try vault.purgeRecycledTextCredentials(olderThan: now.addingTimeInterval(49 * 86_400), using: .allow), [])
        XCTAssertEqual(try vault.purgeRecycledTextCredentials(olderThan: now.addingTimeInterval(51 * 86_400), using: .allow),
                       [remote.id])
        XCTAssertTrue(try vault.listRecycledTextCredentials().isEmpty)
        XCTAssertEqual(try store.readSyncTables { try $0.rows(.recycle) }, [], "the purge ends the clock")
    }

    func testAMovedClockStopsThePurgeWithoutDeletingAnything() throws {
        let library = try makeLibrary()
        let vault = library.vault, store = try library.store, now = Date()
        let credential = try vault.createTextCredential(.init(name: "SYNTHETIC-HELD", value: "synthetic"), using: .allow)
        try vault.deleteTextCredential(id: credential.id, using: .allow)
        try store.writeSyncTables { try $0.startRecycleClock(credentialID: credential.id, at: now.addingTimeInterval(20 * 86_400)) }
        try store.db.write { try $0.execute(sql: "UPDATE sync_recycle SET recycled_at = '2000-01-01T00:00:00Z'") }

        XCTAssertThrowsError(try vault.purgeRecycledTextCredentials(olderThan: now.addingTimeInterval(31 * 86_400), using: .allow)) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_recycle"))
        }
        XCTAssertEqual(try vault.listRecycledTextCredentials().map(\.id), [credential.id])
    }

    func testRestoreAndDeleteEndTheClockAndAnApplyInTheBinNeverMovesIt() throws {
        let library = try makeLibrary()
        let vault = library.vault, store = try library.store
        let credential = try vault.createTextCredential(.init(name: "SYNTHETIC-CLOCK", value: "synthetic"), using: .allow)
        let clock = { try store.readSyncTables { try $0.recycleClock(credentialID: credential.id) } }
        try vault.deleteTextCredential(id: credential.id, using: .allow)
        try store.writeSyncTables {
            try $0.keepRecycleClock(credentialID: credential.id, deletedAt: "2026-12-01T00:00:00Z")
            try $0.keepRecycleClock(credentialID: credential.id, deletedAt: "2026-12-09T00:00:00Z")
        }
        XCTAssertEqual(try clock(), "2026-12-01T00:00:00Z")

        try vault.restoreRecycledTextCredential(id: credential.id, using: .allow)
        XCTAssertNil(try clock(), "any restore deletes the clock in its transaction")
        try vault.deleteTextCredential(id: credential.id, using: .allow)
        XCTAssertNil(try clock(), "a local recycle runs on deleted_at")
        try store.writeSyncTables { try $0.startRecycleClock(credentialID: credential.id, at: Date(timeIntervalSince1970: 1_800_000_000)) }
        XCTAssertEqual(try clock(), "2027-01-15T08:00:00Z")
        try vault.permanentlyDeleteRecycledTextCredential(id: credential.id, using: .allow)
        XCTAssertNil(try clock())
    }

    func testIdentityResetAndItsResumptionDeleteEnvelopesEngineStateAndBothValues() throws {
        enum Interrupt: Error { case powerLoss }
        let library = try makeLibrary()
        let vault = library.vault, store = try library.store
        let credential = try vault.createTextCredential(.init(name: "SYNTHETIC-KEPT", value: "synthetic"), using: .allow)
        let libraryID = SyncID.random()
        try store.writeSyncTables { tables in
            for key in SyncStateKey.allCases { try tables.setState(key, Data(key.rawValue.utf8)) }
            try tables.setState(.binding, SyncBindingPayload(libraryID: libraryID).encoded())
            try tables.save(.records, [itemID, 1, credential.id], payload: Data([1]))
            try tables.save(.envelopes, [digest], payload: Data([2]))
            try tables.save(.chain, sample(.chain), payload: Data([3]))
        }
        try vault.saveSyncAllowRemote(true, libraryID: libraryID)
        try vault.saveSyncWriterMark(.init(deviceID: try XCTUnwrap(DeviceID(rawValue: itemID)), mark: 9))

        library.keys.afterDeviceMutation = { if $0 == .syncAllowRemote { throw Interrupt.powerLoss } }
        XCTAssertThrowsError(try vault.resetDeviceIdentity())
        library.keys.afterDeviceMutation = nil
        XCTAssertNotNil(library.keys.deviceItems[.resetIntent])
        XCTAssertEqual(try store.readSyncTables { try $0.rows(.envelopes).count }, 1, "stopped before the tables")
        XCTAssertThrowsError(try vault.syncAllowRemote(libraryID: libraryID), "nothing reads a value during a reset")

        XCTAssertNil(try vault.resumeDeviceReset())
        XCTAssertTrue(library.keys.deviceItems.isEmpty)
        try store.readSyncTables { tables in
            XCTAssertEqual(try tables.rows(.envelopes), [])
            XCTAssertEqual(try SyncStateKey.allCases.filter { try tables.state($0) != nil },
                           SyncStateKey.allCases.filter { ![.transport, .enrollment, .removals].contains($0) })
            XCTAssertEqual(try tables.binding()?.state, .reset)
            XCTAssertEqual(try tables.rows(.records).count, 1, "the item mapping stays")
            XCTAssertEqual(try tables.rows(.chain).count, 1)
        }
        XCTAssertEqual(try vault.listTextCredentials().map(\.id), [credential.id])
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: libraryID), .missing)
        XCTAssertNil(try vault.syncWriterMark())
    }

    func testSyncKeychainValuesAreAuthenticatedAndBoundToTheirLibrary() throws {
        let library = try makeLibrary()
        let vault = library.vault, libraryID = SyncID.random()
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: libraryID), .missing)
        try vault.saveSyncAllowRemote(false, libraryID: libraryID)
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: libraryID), .off)
        try vault.saveSyncAllowRemote(true, libraryID: libraryID)
        XCTAssertTrue(try vault.syncAllowRemote(libraryID: libraryID).isOn)
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: .random()), .otherLibrary)
        let mark = SyncWriterMark(deviceID: try XCTUnwrap(DeviceID(rawValue: itemID)), mark: 0x0102_0304_0506_0708)
        try vault.saveSyncWriterMark(mark)
        XCTAssertEqual(try vault.syncWriterMark(), mark)
        let tag = DeviceKeyBlobAuthentication.tagLength
        XCTAssertEqual(library.keys.deviceItems[.syncWriterMark]?.count, 25 + tag)

        // Another account's item, or a changed byte, fails authentication.
        let allow = try XCTUnwrap(library.keys.deviceItems[.syncAllowRemote])
        library.keys.deviceItems[.syncAllowRemote] = library.keys.deviceItems[.syncWriterMark]
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: libraryID), .refused)
        var changed = allow
        changed[changed.count - tag - 1] ^= 1
        library.keys.deviceItems[.syncAllowRemote] = changed
        XCTAssertEqual(try vault.syncAllowRemote(libraryID: libraryID), .refused)
        library.keys.deviceItems[.syncWriterMark] = allow
        XCTAssertThrowsError(try vault.syncWriterMark()) {
            XCTAssertEqual($0 as? SyncStorageError, .keychainValueRefused)
        }
        XCTAssertThrowsError(try vault.saveSyncWriterMark(mark), "a refused mark is never overwritten")
        XCTAssertEqual(library.keys.deviceItems[.syncWriterMark], allow)
    }

    func testAnInterruptedWriterMarkReplacementKeepsAtLeastTheCommittedMark() throws {
        enum Interrupt: Error { case powerLoss }
        let device = try XCTUnwrap(DeviceID(rawValue: itemID))
        var boundary = 1
        while true {
            let library = try makeLibrary()
            try library.vault.saveSyncWriterMark(.init(deviceID: device, mark: 1_024))
            var mutations = 0
            let stopAt = boundary
            library.keys.afterDeviceMutation = { _ in
                mutations += 1
                if mutations == stopAt { throw Interrupt.powerLoss }
            }
            let finished = (try? library.vault.saveSyncWriterMark(.init(deviceID: device, mark: 2_048))) != nil
            library.keys.afterDeviceMutation = nil
            library.vault.lock()
            try library.reopen()
            let mark = try XCTUnwrap(library.vault.syncWriterMark(), "boundary \(boundary)").mark
            XCTAssertTrue(mark == 2_048 || (mark == 1_024 && !finished), "boundary \(boundary): \(mark)")
            XCTAssertNil(library.keys.deviceItems[.writeIntent], "boundary \(boundary)")
            if finished { break }
            boundary += 1
        }
        XCTAssertGreaterThan(boundary, 2, "the replacement was interrupted between its delete and add")
    }

    func testTheWriterMarkNeverGoesDownForTheSameDevice() throws {
        let vault = try makeLibrary().vault
        let device = try XCTUnwrap(DeviceID(rawValue: itemID))
        let other = try XCTUnwrap(DeviceID(rawValue: Data(repeating: 0x55, count: 16)))
        try vault.saveSyncWriterMark(.init(deviceID: device, mark: 2_048))
        XCTAssertThrowsError(try vault.saveSyncWriterMark(.init(deviceID: device, mark: 2_047))) {
            XCTAssertEqual($0 as? SyncStorageError, .writerMarkRegression)
        }
        try vault.saveSyncWriterMark(.init(deviceID: device, mark: 2_048))
        XCTAssertEqual(try vault.syncWriterMark(), SyncWriterMark(deviceID: device, mark: 2_048))
        try vault.saveSyncWriterMark(.init(deviceID: other, mark: 1))
        XCTAssertEqual(try vault.syncWriterMark(), SyncWriterMark(deviceID: other, mark: 1), "another identity's mark replaces it")
    }

    func testDirectEventSavesAlsoKeepTheNewest256() throws {
        let store = try makeLibrary().store
        try store.writeSyncTables { tables in
            for sequence in 1...257 { try tables.save(.events, [sequence], payload: Data("synthetic-\(sequence)".utf8)) }
        }
        let events = try store.readSyncTables { try $0.rows(.events) }
        XCTAssertEqual(events.count, SyncTables.eventCapacity)
        XCTAssertEqual(events.first?.columns, [2.databaseValue])
    }

    private func assertRefused(_ store: VaultStore, _ table: SyncTable, _ message: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try store.readSyncTables { try $0.rows(table) }, message, file: file, line: line) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: table.rawValue), message, file: file, line: line)
        }
    }

    // MARK: Raw rows

    func rawRow(_ store: VaultStore, _ table: SyncTable) throws -> [DatabaseValue] {
        let names = table.columns.map(\.name) + ["sealed"]
        return try store.db.read { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: """
                SELECT \(names.map(\.quotedDatabaseIdentifier).joined(separator: ", ")) FROM \(table.rawValue.quotedDatabaseIdentifier)
                """))
            return names.map { row[$0] }
        }
    }

    func replaceRaw(_ store: VaultStore, _ table: SyncTable, _ values: some Collection<DatabaseValue>) throws {
        let names = (table.columns.map(\.name) + ["sealed"]).map(\.quotedDatabaseIdentifier)
        try store.db.write { db in
            try db.execute(sql: "DELETE FROM \(table.rawValue.quotedDatabaseIdentifier)")
            try db.execute(sql: """
                INSERT INTO \(table.rawValue.quotedDatabaseIdentifier) (\(names.joined(separator: ", ")))
                VALUES (\(Array(repeating: "?", count: names.count).joined(separator: ", ")))
                """, arguments: StatementArguments(Array(values)))
        }
    }
}
