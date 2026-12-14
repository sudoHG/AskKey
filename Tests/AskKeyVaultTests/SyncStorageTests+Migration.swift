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
        XCTAssertTrue(reopened.hasSyncTables)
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
            completed = store.hasSyncTables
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
