import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// `askkey-0004-sync` (credential-sync spec → Local storage): the tables
/// exactly as specified, no backfill, the downgrade refusal and the
/// first-creation discard rule. Uses the helpers of `CurrentLibraryAdoptionTests`.
extension CurrentLibraryAdoptionTests {
    /// Copied from the specification, independently of the migration's own SQL.
    static let specifiedSyncTablesSQL = """
        CREATE TABLE "sync_state"     ("key" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_records"   ("item_id" BLOB PRIMARY KEY, "kind" INTEGER NOT NULL, "credential_id" TEXT UNIQUE, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_inbound"   ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_held"      ("item_id" BLOB NOT NULL, "digest" BLOB NOT NULL, "reason" INTEGER NOT NULL, "sealed" BLOB NOT NULL, PRIMARY KEY ("item_id", "digest"));
        CREATE TABLE "sync_outbound"  ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_chain"     ("digest" BLOB PRIMARY KEY, "position" INTEGER NOT NULL, "predecessor" BLOB NOT NULL, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_envelopes" ("envelope_digest" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_heads"     ("member" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_recycle"   ("credential_id" TEXT PRIMARY KEY, "recycled_at" TEXT NOT NULL, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_events"    ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_exposures" ("entry_id" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
        CREATE TABLE "sync_set_aside" ("record_name" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
        CREATE INDEX "sync_inbound_record_name" ON "sync_inbound"("record_name");
        CREATE INDEX "sync_outbound_record_name" ON "sync_outbound"("record_name");
        """

    func testAdoptedFixtureGainsOnlyEmptySyncTables() throws {
        let (paths, keys) = try fixtureLibrary()
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        defer { try? opened.store.close() }
        XCTAssertEqual(try identifiers(opened.store), Self.currentIdentifiers)
        try opened.store.db.read { db in
            let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'sync_*'")
            XCTAssertEqual(Set(tables), Set(SyncTable.allCases.map(\.rawValue)))
            for table in tables { XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)"), 0, table) }
        }
    }

    /// The 0003-era identifier check of `CurrentLibrarySchema.opening`, frozen.
    private static func frozen0003HistoryGate(_ db: Database) throws {
        let identifiers = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        let baseline = "askkey-0001-baseline", drop = "askkey-0002-drop-legacy-tables"
        let legacy = ["v1", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11",
                      "v12-remove-folder-associations", "v13-remove-project-path",
                      "v14-authenticated-credentials", "v15-file-write-receipts"]
        guard [[baseline], legacy, [baseline, drop], [baseline, drop, "askkey-0003-component-metadata"]]
            .contains(identifiers) else { throw VaultBootstrapError.unsupportedMigrations }
    }

    func testABuildWithout0004RefusesTheLibraryWithTheUnsupportedHistoryMessage() throws {
        let earlier = try temporaryDirectory().appendingPathComponent("vault.db")
        let store = try VaultStore(path: earlier.path)
        try store.migrate(componentMetadataKey: VaultCrypto.generateKey())
        XCTAssertNoThrow(try store.db.read(Self.frozen0003HistoryGate), "the frozen gate accepts a 0003 library")
        try store.close()

        let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: MemoryAppKeyStore())
        try opened.store.close()
        let before = try directoryBytes(paths.directory)
        try CurrentLibrarySnapshot.withCopy(of: paths.currentDatabase) { copy in
            let database = try DatabaseQueue(path: copy.path)
            defer { try? database.close() }
            XCTAssertThrowsError(try database.read(Self.frozen0003HistoryGate)) {
                XCTAssertEqual($0 as? VaultBootstrapError, .unsupportedMigrations)
                XCTAssertEqual($0.localizedDescription,
                               "The library has an unsupported migration history. Existing data was not changed.")
            }
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
    }

    /// 0004 gained its two indexes before any release had it. A library a development build made without them is
    /// refused, with its key and, though empty, without one, and nothing in its directory changes.
    func testALibraryWhose0004HasNoIndexesIsOnlyRefused() throws {
        for hasKey in [true, false] {
            let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
            let keys = MemoryAppKeyStore()
            let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
            try opened.store.db.write { db in
                XCTAssertEqual(try String.fetchAll(db, sql: """
                    SELECT name FROM sqlite_master WHERE type = 'index' AND name GLOB 'sync_*' ORDER BY name
                    """), ["sync_inbound_record_name", "sync_outbound_record_name"])
                try db.execute(sql: "DROP INDEX sync_inbound_record_name; DROP INDEX sync_outbound_record_name")
            }
            try opened.store.close()
            if !hasKey {
                keys.pendingKey = keys.appKey
                keys.appKey = nil
            }
            keys.mutations = 0
            let before = try directoryBytes(paths.directory)
            XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys), "with its key: \(hasKey)") {
                XCTAssertEqual($0 as? VaultBootstrapError, .schemaMismatch)
            }
            XCTAssertEqual(try directoryBytes(paths.directory), before)
            XCTAssertEqual(keys.mutations, 0)
        }
    }

    func testEmptyFirstCreationAt0004IsDiscardedUnlessASyncTableHasOrHadARow() throws {
        let variants: [SyncTable?] = [nil] + SyncTable.allCases
        for table in variants {
            for deletesRow in table?.isSequenced == true ? [false, true] : [false] {
                let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
                let keys = MemoryAppKeyStore()
                let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
                XCTAssertEqual(try identifiers(opened.store), Self.currentIdentifiers)
                if let table {
                    let values = table.columns.map { column -> String in
                        switch column.type {
                        case .text: return "'x'"
                        case .integer: return "1"
                        case .blob: return "x'01'"
                        }
                    }
                    try opened.store.db.write { db in
                        let name = table.rawValue.quotedDatabaseIdentifier
                        try db.execute(sql: "INSERT INTO \(name) VALUES (\((values + ["x'00'"]).joined(separator: ", ")))")
                        if deletesRow { try db.execute(sql: "DELETE FROM \(name)") }
                    }
                }
                try opened.store.close()
                keys.pendingKey = keys.appKey
                keys.appKey = nil
                guard let table else {
                    let recreated = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
                    defer { try? recreated.store.close() }
                    XCTAssertTrue(recreated.created)
                    continue
                }
                let before = try directoryBytes(paths.directory)
                XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys), table.rawValue) {
                    XCTAssertEqual($0 as? VaultBootstrapError, .missingKey)
                }
                XCTAssertEqual(try directoryBytes(paths.directory), before)
            }
        }
    }
}
