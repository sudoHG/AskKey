import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// `askkey-0004-sync`: a failed or interrupted 0004 leaves a working 0003
/// library, and a later open completes it once.
extension SyncStorageTests {
    func testFailed0004LeavesAWorking0003LibraryUntilALaterOpenCompletesIt() throws {
        let (url, key) = try componentMetadataLibrary()
        let store = try VaultStore(path: url.path)
        try limitGrowth(store, extraPages: 0)
        let vault = Vault(store: store, key: key)
        XCTAssertFalse(try vault.isSyncStorageAvailable)
        XCTAssertEqual(store.syncSchema, .beforeSync)
        XCTAssertNil(store.componentMetadataIssue, "a 0004 error is no component-metadata issue")
        XCTAssertTrue(store.hasComponentMetadataColumn)
        XCTAssertEqual(try history(store), CurrentLibrarySchema.componentMetadataIdentifiers)
        XCTAssertThrowsError(try store.readSyncTables { try $0.rows(.state) }) {
            XCTAssertEqual($0 as? SyncStorageError, .unavailable)
        }

        // The 0003 library opens, writes and purges as before, with agent access unpaused.
        try limitGrowth(store, extraPages: nil)
        try vault.beginManagementSession(using: .allow)
        let kept = try vault.createTextCredential(.init(name: "SYNTHETIC-KEPT", value: "synthetic",
                                                        environmentVariable: "SYNTHETIC_KEPT", permission: .allowed),
                                                  using: .allow)
        let recycled = try vault.createTextCredential(.init(name: "SYNTHETIC-RECYCLED", value: "synthetic"), using: .allow)
        try vault.deleteTextCredential(id: recycled.id, using: .allow)
        // An unconfirmed state is settled by each transaction's own schema read.
        store.syncSchema = .unconfirmed
        XCTAssertThrowsError(try store.writeSyncTables { try $0.setState(.binding, Data()) })
        XCTAssertEqual(try vault.purgeRecycledTextCredentials(olderThan: Date().addingTimeInterval(31 * 86_400), using: .allow),
                       [recycled.id])
        XCTAssertFalse(try vault.agentAccessPolicyState().isPaused)
        XCTAssertEqual(try vault.brokerCredentialCatalog().map(\.name), ["SYNTHETIC-KEPT"])
        XCTAssertEqual(try history(store), CurrentLibrarySchema.componentMetadataIdentifiers)
        vault.lock()
        try store.close()

        let reopened = try VaultStore(path: url.path, authenticationKey: key)
        defer { try? reopened.close() }
        reopened.bindCredentialAuthenticationKey(key)
        XCTAssertEqual(reopened.syncSchema, .current)
        XCTAssertEqual(try history(reopened), CurrentLibrarySchema.currentIdentifiers)
        XCTAssertEqual(try reopened.readSyncTables { try $0.rows(.records) }, [], "no backfill")
        XCTAssertEqual(try reopened.fetchAllCredentials().map(\.id), [kept.id])
    }

    func testAn0004InterruptedAtEachPointRollsBackCompletelyThenCompletesOnce() throws {
        let (url, key) = try componentMetadataLibrary()
        let before = try schema(url)
        var failures = 0, completed = false
        for extraPages in 0..<64 {
            let store = try VaultStore(path: url.path)
            defer { try? store.close() }
            try limitGrowth(store, extraPages: extraPages)
            try store.prepareComponentMetadata(using: key)
            completed = store.syncSchema == .current
            if completed { break }
            failures += 1
            XCTAssertEqual(try history(store), CurrentLibrarySchema.componentMetadataIdentifiers)
            XCTAssertEqual(try store.db.read(CurrentLibrarySchema.normalizedSchema), before, "no table survives a rollback")
        }
        XCTAssertTrue(completed)
        XCTAssertGreaterThan(failures, 2, "the migration stopped partway several times")
        let current = try schema(url)
        let store = try VaultStore(path: url.path, authenticationKey: key)
        defer { try? store.close() }
        try store.prepareComponentMetadata(using: key)
        try CurrentLibrarySchema.migrator(componentMetadataKey: key).migrate(store.db)
        XCTAssertEqual(try history(store), CurrentLibrarySchema.currentIdentifiers)
        XCTAssertEqual(try store.db.read(CurrentLibrarySchema.normalizedSchema), current)
        XCTAssertEqual(try store.db.read(CurrentLibrarySchema.opening), .current)
    }

    func testATransient0004FailureIsNotRetriedByAdoptionAndALaterOpeningCompletesIt() throws {
        let (url, key) = try componentMetadataLibrary()
        // Another connection holds the write lock while the store opens, so
        // 0004's immediate transaction is busy once; the lock is then released.
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let blocker = try DatabaseQueue(path: url.path, configuration: configuration)
        try blocker.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }
        let opened = Result { try VaultStore(path: url.path, authenticationKey: key) }
        try blocker.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
        try blocker.close()
        let store = try opened.get()
        XCTAssertNil(store.componentMetadataIssue)
        XCTAssertEqual(store.syncSchema, .beforeSync)

        let vault = Vault(store: store, key: key)
        XCTAssertFalse(try vault.isSyncStorageAvailable, "adoption keeps the opening's outcome")
        XCTAssertEqual(try history(store), CurrentLibrarySchema.componentMetadataIdentifiers)
        vault.lock()
        try store.close()
        let reopened = try VaultStore(path: url.path, authenticationKey: key)
        defer { try? reopened.close() }
        XCTAssertEqual(reopened.syncSchema, .current)
        XCTAssertEqual(try history(reopened), CurrentLibrarySchema.currentIdentifiers)
    }

    func testAPopulatedCurrentLibraryKeepsItsSyncRulesThroughAdoptionAndUnconfirmedReads() throws {
        let library = try makeLibrary()
        let vault = library.vault, now = Date()
        let credential = try vault.createTextCredential(.init(name: "SYNTHETIC-POPULATED", value: "synthetic"), using: .allow)
        try vault.deleteTextCredential(id: credential.id, using: .allow)
        try library.store.writeSyncTables { tables in
            try tables.startRecycleClock(credentialID: credential.id, at: now.addingTimeInterval(20 * 86_400))
            try tables.save(.envelopes, [Data(repeating: 0x22, count: 32)], payload: Data([1]))
        }
        vault.lock()
        try library.reopen()
        try vault.beginManagementSession(using: .allow)
        let store = try library.store
        XCTAssertEqual(store.syncSchema, .current, "bootstrap and adoption keep the confirmed schema")

        // A schema read that failed during preparation leaves the state
        // unconfirmed; adoption's second preparation does not change it.
        store.syncSchema = .unconfirmed
        try store.prepareComponentMetadata(using: try library.key)
        XCTAssertEqual(store.syncSchema, .unconfirmed)
        XCTAssertTrue(try vault.isSyncStorageAvailable)
        XCTAssertEqual(try vault.purgeRecycledTextCredentials(olderThan: now.addingTimeInterval(31 * 86_400), using: .allow),
                       [], "the recycle clock still decides")
        XCTAssertNil(try vault.resetDeviceIdentity())
        XCTAssertEqual(try store.readSyncTables { try $0.rows(.envelopes) }, [], "reset still deletes the envelopes")
        XCTAssertNotNil(try store.readSyncTables { try $0.recycleClock(credentialID: credential.id) })
    }

    /// #464 R5 Astra R1-5: a lookup by record name in either queue uses the index 0004 creates for it.
    func testARecordNameLookupInAQueueUsesItsIndex() throws {
        let library = try makeLibrary()
        try library.store.readSyncTables { tables in
            for table in [SyncTable.inbound, .outbound] {
                var statement: String?
                tables.db.trace { statement = "\($0)" }
                XCTAssertEqual(try tables.rows(table, where: ["record_name": "i_synthetic"]), [])
                tables.db.trace(options: [])
                let plan = try Row.fetchAll(tables.db, sql: "EXPLAIN QUERY PLAN \(try XCTUnwrap(statement))", arguments: ["x"])
                    .map { row -> String in row["detail"] }
                XCTAssertTrue(plan.contains { $0.contains("USING INDEX \(table.rawValue)_record_name") }, "\(plan)")
            }
        }
    }

    /// A library left at 0003 by a build before 0004.
    private func componentMetadataLibrary() throws -> (URL, SymmetricKey) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AskKeySync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("vault.db"), key = VaultCrypto.generateKey()
        let store = try VaultStore(path: url.path)
        store.bindCredentialAuthenticationKey(key)
        try store.migrate(componentMetadataKey: key)
        XCTAssertEqual(try history(store), CurrentLibrarySchema.componentMetadataIdentifiers)
        try store.close()
        return (url, key)
    }

    /// SQLite then refuses to grow the file past `extraPages`; nil lifts the limit.
    private func limitGrowth(_ store: VaultStore, extraPages: Int?) throws {
        try store.db.writeWithoutTransaction { db in
            let pages = try XCTUnwrap(Int.fetchOne(db, sql: "PRAGMA page_count"))
            try db.execute(sql: "PRAGMA max_page_count = \(extraPages.map { pages + $0 } ?? 1_073_741_823)")
        }
    }

    private func history(_ store: VaultStore) throws -> [String] {
        try store.db.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") }
    }

    private func schema(_ url: URL) throws -> [String] {
        try CurrentLibrarySnapshot.withCopy(of: url) { copy in
            let database = try DatabaseQueue(path: copy.path)
            defer { try? database.close() }
            return try database.read(CurrentLibrarySchema.normalizedSchema)
        }
    }
}
