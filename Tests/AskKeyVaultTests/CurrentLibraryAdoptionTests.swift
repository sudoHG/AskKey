import CryptoKit
import Foundation
import GRDB
import XCTest
import AskKeyBroker
@testable import AskKeyVault

final class CurrentLibraryAdoptionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testNewLibraryMatchesAdoptedFixtureSchema() throws {
        let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
        let keys = MemoryAppKeyStore()
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        defer { try? opened.store.close() }
        let (fixturePaths, fixtureKeys) = try fixtureLibrary()
        let adopted = try VaultBootstrap.openCurrent(paths: fixturePaths, keyStore: fixtureKeys)
        defer { try? adopted.store.close() }
        let schema = try opened.store.db.read { try CurrentLibrarySchema.normalizedSchema($0) }
        XCTAssertEqual(schema, try adopted.store.db.read { try CurrentLibrarySchema.normalizedSchema($0) })
        XCTAssertEqual(schema, try v15SchemaWithoutLegacyTables())
        XCTAssertEqual(try identifiers(opened.store), Self.currentIdentifiers)
        XCTAssertEqual(try identifiers(adopted.store), Self.currentIdentifiers)
        XCTAssertEqual(try existingLegacyTables(opened.store), [])
        XCTAssertEqual(keys.appKey?.count, 32)
        XCTAssertNil(keys.pendingKey)
    }

    func testAdoptionPreservesEveryManifestItemAndAllOtherRowsAndSecondOpenChangesNothing() throws {
        XCTAssertFalse(KeychainQuery.systemKeychainAllowed)
        let (paths, keys) = try fixtureLibrary()
        var original = try allDataRows(paths.currentDatabase)
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        XCTAssertEqual(try identifiers(opened.store), Self.currentIdentifiers)
        XCTAssertEqual(try existingLegacyTables(opened.store), [])
        XCTAssertEqual(try opened.store.db.read { try CurrentLibrarySchema.normalizedSchema($0) },
                       try v15SchemaWithoutLegacyTables())
        try opened.store.close()
        for table in CurrentLibrarySchema.legacyTables { XCTAssertNotNil(original.removeValue(forKey: table), table) }
        XCTAssertEqual(try allDataRows(paths.currentDatabase), original)
        XCTAssertEqual(keys.mutations, 1, "only the best-effort deletePendingKey")
        let before = try directoryBytes(paths.directory)
        let second = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try second.store.close()
        let after = try directoryBytes(paths.directory)
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for name in before.keys { XCTAssertEqual(after[name], before[name], name) }
        XCTAssertEqual(keys.mutations, 2)
        XCTAssertNil(keys.pendingKey)
        let verified = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        defer { try? verified.store.close() }
        try verifyManifest(store: verified.store, key: verified.key, directory: paths.directory)
    }

    func testAdoptionIgnoresHistoricalSiblingsAndPendingFiles() throws {
        let (paths, keys) = try fixtureLibrary()
        let siblings = ["vault.db", "credentials.db", "migration-v2.journal", "migration.journal",
                        "credentials-v2.db.pending-shm", "credentials-v2.db.pending-wal",
                        "credentials-v2.db.pending", "migration-unknown.journal"]
        for name in siblings {
            let bytes = name.contains("pending") ? Data() : Data("SYNTHETIC-opaque-\(name)".utf8)
            try bytes.write(to: paths.directory.appendingPathComponent(name))
        }
        let before = try directoryBytes(paths.directory)
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try opened.store.close()
        let after = try directoryBytes(paths.directory)
        for name in siblings { XCTAssertEqual(after[name], before[name], name) }
        XCTAssertEqual(keys.mutations, 1, "only the best-effort deletePendingKey")
    }

    func testUnknownExtraIdentifierFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "INSERT INTO grdb_migrations VALUES ('unknown')", error: .unsupportedMigrations)
    }

    func testMissingLegacyIdentifierFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v7'", error: .unsupportedMigrations)
    }

    func testMissingMigrationTableFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "DROP TABLE grdb_migrations", error: .unsupportedMigrations)
    }

    func testExtraColumnFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "ALTER TABLE credentials ADD COLUMN unknown TEXT", error: .schemaMismatch)
    }

    func testExtraTriggerFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "CREATE TRIGGER unknown AFTER DELETE ON grdb_migrations BEGIN DELETE FROM credentials; END",
                           error: .schemaMismatch)
    }

    func testSQLiteLikeUserTableFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "CREATE TABLE sqliteExtra (value TEXT)", error: .schemaMismatch)
    }

    func testUnexpectedSQLiteStatisticsTableFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: "ANALYZE", error: .schemaMismatch)
    }

    func testBaselineWithSchemaMismatchFailsWithoutChangingAnyFile() throws {
        try assertRejected(sql: """
            DELETE FROM grdb_migrations;
            INSERT INTO grdb_migrations VALUES ('askkey-0001-baseline');
            ALTER TABLE config ADD COLUMN unknown TEXT;
            """, error: .schemaMismatch)
    }

    func testPendingKeyWithLegacyV15HistoryFailsWithoutChangingAnyFile() throws {
        let (paths, keys) = try fixtureLibrary()
        keys.pendingKey = keys.appKey
        keys.appKey = nil
        let pending = keys.pendingKey
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .missingKey)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
        XCTAssertEqual(keys.pendingKey, pending)
        XCTAssertNil(keys.appKey)
    }

    func testPendingKeyIsDiscardedAndUnfinishedFirstCreationIsRecreated() throws {
        let (paths, keys) = try unfinishedFirstCreation()
        let pending = try XCTUnwrap(keys.pendingKey)
        try addHistoricalSiblings(paths)
        let before = try directoryBytes(paths.directory)
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        let generated = VaultCrypto.keyToData(opened.key)
        XCTAssertNotEqual(generated, pending)
        XCTAssertEqual(try identifiers(opened.store), Self.currentIdentifiers)
        XCTAssertEqual(try existingLegacyTables(opened.store), [])
        try opened.store.close()
        let after = try directoryBytes(paths.directory)
        XCTAssertNotEqual(after["credentials-v2.db"], before["credentials-v2.db"])
        for (name, bytes) in before where name != "credentials-v2.db" { XCTAssertEqual(after[name], bytes, name) }
        XCTAssertEqual(keys.appKey, generated)
        XCTAssertNil(keys.pendingKey)
        XCTAssertEqual(keys.mutations, 4)

        let reopened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        defer { try? reopened.store.close() }
        XCTAssertEqual(VaultCrypto.keyToData(reopened.key), generated)
        let vault = Vault(store: reopened.store, key: reopened.key)
        _ = try vault.createTextCredential(.init(name: "SYNTHETIC-TOKEN", value: "synthetic",
                                                 environmentVariable: "SYNTHETIC_TOKEN", permission: .allowed),
                                           using: .deny)
        XCTAssertEqual(try vault.brokerCredentialCatalog(cancellation: .init()).count, 1)
        XCTAssertEqual(keys.mutations, 5, "the App-key reopen only calls deletePendingKey")
    }

    func testMalformedAppKeyWithPendingKeyAndUnfinishedDatabaseFailsClosed() throws {
        let appKey = Data(repeating: 1, count: 31)
        let (paths, keys) = try unfinishedFirstCreation()
        keys.appKey = appKey
        let pending = keys.pendingKey
        try addHistoricalSiblings(paths)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.currentDatabase.path)
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .invalidKey)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(try permissions(paths.directory), 0o755)
        XCTAssertEqual(try permissions(paths.currentDatabase), 0o644)
        XCTAssertEqual(keys.appKey, appKey)
        XCTAssertEqual(keys.pendingKey, pending)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testAppKeyOpensLibraryWithoutCredentialRowsAndLeavesDifferentPendingKey() throws {
        let appKey = Data(repeating: 1, count: 32)
        let (paths, keys) = try unfinishedFirstCreation()
        keys.appKey = appKey
        let pending = try XCTUnwrap(keys.pendingKey)
        XCTAssertNotEqual(pending, appKey)
        try addHistoricalSiblings(paths)
        try assertEmptyAppKeyUpgradePreservesFiles(paths: paths, keys: keys, appKey: appKey)
        XCTAssertEqual(keys.appKey, appKey)
        XCTAssertEqual(keys.pendingKey, pending)
        XCTAssertEqual(keys.mutations, 0, "the different pending key is neither used nor deleted")
    }

    func testAppKeyOpensLibraryWithoutCredentialRowsWhenPendingKeyCannotBeRead() throws {
        let (paths, keys) = try unfinishedFirstCreation()
        let pending = try XCTUnwrap(keys.pendingKey)
        keys.appKey = pending
        keys.pendingLoadFailure = AppKeyStoreError.securityFailure(errSecInteractionNotAllowed)
        try assertEmptyAppKeyUpgradePreservesFiles(paths: paths, keys: keys, appKey: pending)
        XCTAssertEqual(keys.appKey, pending)
        XCTAssertEqual(keys.pendingKey, pending)
        XCTAssertEqual(keys.mutations, 0, "an unreadable pending key is never deleted")
    }

    func testPromotedKeyWithLeftoverPendingDuplicateOpensUnfinishedDatabaseAndDeletesIt() throws {
        let (paths, keys) = try unfinishedFirstCreation()
        keys.appKey = keys.pendingKey
        let key = keys.appKey
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try opened.store.close()
        XCTAssertEqual(keys.appKey, key)
        XCTAssertNil(keys.pendingKey)
        XCTAssertEqual(keys.mutations, 1)
    }

    func testStalePendingKeyIsDeletedAfterAuthenticatedAppKeyOpen() throws {
        let (paths, keys) = try fixtureLibrary()
        let appKey = keys.appKey
        keys.pendingKey = Data(repeating: 9, count: 32)
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try opened.store.close()
        XCTAssertEqual(keys.appKey, appKey)
        XCTAssertNil(keys.pendingKey)
        XCTAssertEqual(keys.mutations, 1)
    }

    func testSuccessfulOpenTightensPermissionsAndFailedOpenLeavesThem() throws {
        let (paths, keys) = try fixtureLibrary()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.currentDatabase.path)
        let appKey = keys.appKey
        keys.appKey = Data(repeating: 1, count: 32)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys))
        XCTAssertEqual(try permissions(paths.directory), 0o755)
        XCTAssertEqual(try permissions(paths.currentDatabase), 0o644)

        keys.appKey = appKey
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try opened.store.close()
        let before = try directoryBytes(paths.directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.currentDatabase.path)
        let reopened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        try reopened.store.close()
        XCTAssertEqual(try permissions(paths.directory), 0o700)
        XCTAssertEqual(try permissions(paths.currentDatabase), 0o600)
        XCTAssertEqual(try directoryBytes(paths.directory), before, "tightening changes metadata only")
        XCTAssertEqual(keys.mutations, 2, "one best-effort deletePendingKey per successful open")
    }

    func testPendingKeyWithCredentialRowFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(error: .missingKey) { paths, pending in
            try self.insertAuthenticatedCredential(into: paths, key: pending)
        }
    }

    func testPendingKeyWithExtraConfigKeyFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(sql: "INSERT INTO config (key, value) VALUES ('SYNTHETIC-extra', 'x')",
                                  error: .missingKey)
    }

    func testPendingKeyWithForeignActiveProjectFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(sql: "UPDATE config SET value = 'SYNTHETIC-other' WHERE key = 'active_project_id'",
                                  error: .missingKey)
    }

    func testPendingKeyWithChangedSeedEnvironmentFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(baselineOnly: true, sql: "UPDATE environments SET color = 'SYNTHETIC-red'",
                                  error: .missingKey)
    }

    func testPendingKeyWithExtraProjectFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(baselineOnly: true, sql: """
            INSERT INTO projects (id, name, active_environment, icon, created_at, updated_at)
            VALUES ('SYNTHETIC-project', 'SYNTHETIC', 'Default', 'folder', 'now', 'now')
            """, error: .missingKey)
    }

    func testPendingKeyWithActivityRowFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(baselineOnly: true, sql: """
            INSERT INTO activity_log (id, secret_name, project_name, environment_name, source, accessed_at)
            VALUES ('SYNTHETIC', 'S', 'P', 'E', 'cli', 'now')
            """, error: .missingKey)
    }

    func testPendingKeyWithUnknownIdentifierFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(sql: "INSERT INTO grdb_migrations VALUES ('unknown')", error: .unsupportedMigrations)
    }

    func testPendingKeyWithSchemaMismatchFailsWithoutChangingAnyFileOrKey() throws {
        try assertPendingRejected(sql: "ALTER TABLE config ADD COLUMN unknown TEXT", error: .schemaMismatch)
    }

    func testUnfinishedDatabaseWithoutAnyKeyIsRecreated() throws {
        let (paths, keys) = try unfinishedFirstCreation()
        keys.pendingKey = nil
        try addHistoricalSiblings(paths)
        let before = try directoryBytes(paths.directory)
        let opened = try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)
        XCTAssertTrue(opened.created)
        try opened.store.close()
        let after = try directoryBytes(paths.directory)
        XCTAssertNotEqual(after["credentials-v2.db"], before["credentials-v2.db"])
        for (name, bytes) in before where name != "credentials-v2.db" { XCTAssertEqual(after[name], bytes, name) }
        XCTAssertNotNil(keys.appKey)
        XCTAssertNil(keys.pendingKey)
        XCTAssertEqual(keys.mutations, 4)
    }

    func testDatabaseWithoutAnyKeyFailsWithoutChangingAnyFile() throws {
        let (paths, _) = try fixtureLibrary()
        let keys = MemoryAppKeyStore()
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .missingKey)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testRollbackJournalFailsWithoutChangingAnyFile() throws {
        let (paths, keys) = try fixtureLibrary()
        try Data("SYNTHETIC-unknown-journal".utf8).write(to: URL(fileURLWithPath: paths.currentDatabase.path + "-journal"))
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .invalidState)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testSymbolicLinkDatabaseFailsWithoutChangingAnyFile() throws {
        let (paths, keys) = try fixtureLibrary()
        let target = paths.directory.appendingPathComponent("SYNTHETIC-target.db")
        try FileManager.default.moveItem(at: paths.currentDatabase, to: target)
        try FileManager.default.createSymbolicLink(at: paths.currentDatabase, withDestinationURL: target)
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .invalidState)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testInvalidKeyFailsWithoutChangingAnyFile() throws {
        let (paths, keys) = try fixtureLibrary()
        keys.appKey = Data(repeating: 1, count: 31)
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .invalidKey)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testWrongKeyFailsBeforeAdoptionWithoutChangingAnyFile() throws {
        let (paths, keys) = try fixtureLibrary()
        keys.appKey = Data(repeating: 1, count: 32)
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys))
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testUnauthenticatedCredentialFailsBeforeAdoptionWithoutChangingAnyFile() throws {
        try assertRejected(sql: "UPDATE credentials SET authentication_tag = NULL", error: nil)
    }

    func testUnknownIdentifierInLiveWALFailsWithoutChangingDatabaseOrSidecars() throws {
        let (paths, keys) = try fixtureLibrary()
        var configuration = Configuration()
        configuration.journalMode = .wal
        let writer = try DatabaseQueue(path: paths.currentDatabase.path, configuration: configuration)
        defer { try? writer.close() }
        try writer.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('unknown-wal')") }
        let before = try directoryBytes(paths.directory)
        XCTAssertNotNil(before["credentials-v2.db-wal"])
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, .unsupportedMigrations)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    func testNormalizationPreservesQuotedValues() {
        XCTAssertEqual(CurrentLibrarySchema.normalizeSQL("CREATE  TABLE \"x\" (v TEXT DEFAULT 'a b')"),
                       CurrentLibrarySchema.normalizeSQL("create table \"x\"(v text default 'a b')"))
        XCTAssertNotEqual(CurrentLibrarySchema.normalizeSQL("DEFAULT 'a b'"),
                          CurrentLibrarySchema.normalizeSQL("DEFAULT 'ab'"))
        XCTAssertNotEqual(CurrentLibrarySchema.normalizeSQL("DEFAULT 'A'"),
                          CurrentLibrarySchema.normalizeSQL("DEFAULT 'a'"))
        XCTAssertNotEqual(CurrentLibrarySchema.normalizeSQL("v TEXT NOT NULL"),
                          CurrentLibrarySchema.normalizeSQL("v TEXTNOT NULL"))
    }

    func assertRejected(sql: String, error: VaultBootstrapError?) throws {
        let (paths, keys) = try fixtureLibrary()
        let database = try DatabaseQueue(path: paths.currentDatabase.path)
        try database.write { try $0.execute(sql: sql) }
        try database.close()
        try Data("SYNTHETIC-sibling".utf8).write(to: paths.directory.appendingPathComponent("vault.db"))
        try Data().write(to: paths.directory.appendingPathComponent("credentials-v2.db.pending-wal"))
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            if let error { XCTAssertEqual($0 as? VaultBootstrapError, error) }
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.mutations, 0)
    }

    static let currentIdentifiers = ["askkey-0001-baseline", "askkey-0002-drop-legacy-tables",
                                     "askkey-0003-component-metadata", "askkey-0004-sync"]

    private struct InterruptedCreation: Error {}

    /// Produces the real on-disk state of a first creation interrupted
    /// between database initialization and pending-key promotion.
    func unfinishedFirstCreation() throws -> (VaultBootstrapPaths, MemoryAppKeyStore) {
        let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
        let keys = MemoryAppKeyStore()
        keys.promotionFailure = InterruptedCreation()
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertTrue($0 is InterruptedCreation)
        }
        keys.promotionFailure = nil
        keys.mutations = 0
        XCTAssertNil(keys.appKey)
        XCTAssertEqual(keys.pendingKey?.count, 32)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.directory.path), ["credentials-v2.db"])
        return (paths, keys)
    }

    func addHistoricalSiblings(_ paths: VaultBootstrapPaths) throws {
        try Data("SYNTHETIC-sibling".utf8).write(to: paths.directory.appendingPathComponent("vault.db"))
        try Data("SYNTHETIC-journal".utf8).write(to: paths.directory.appendingPathComponent("migration-v2.journal"))
        try Data().write(to: paths.directory.appendingPathComponent("credentials-v2.db.pending-wal"))
    }

    func assertPendingRejected(baselineOnly: Bool = false, sql: String, error: VaultBootstrapError) throws {
        try assertPendingRejected(baselineOnly: baselineOnly, error: error) { paths, _ in
            let database = try DatabaseQueue(path: paths.currentDatabase.path)
            try database.write { try $0.execute(sql: sql) }
            try database.close()
        }
    }

    func assertPendingRejected(
        baselineOnly: Bool = false, pendingKey: Data? = nil, error: VaultBootstrapError,
        mutate: (VaultBootstrapPaths, Data) throws -> Void
    ) throws {
        let (paths, keys) = try baselineOnly ? unfinishedBaselineCreation() : unfinishedFirstCreation()
        try mutate(paths, try XCTUnwrap(keys.pendingKey))
        if let pendingKey { keys.pendingKey = pendingKey }
        let pending = keys.pendingKey
        try addHistoricalSiblings(paths)
        let before = try directoryBytes(paths.directory)
        XCTAssertThrowsError(try VaultBootstrap.openCurrent(paths: paths, keyStore: keys)) {
            XCTAssertEqual($0 as? VaultBootstrapError, error)
        }
        XCTAssertEqual(try directoryBytes(paths.directory), before)
        XCTAssertEqual(keys.pendingKey, pending)
        XCTAssertNil(keys.appKey)
        XCTAssertEqual(keys.mutations, 0)
    }

    func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/v15"))
    }

    func fixtureLibrary() throws -> (VaultBootstrapPaths, MemoryAppKeyStore) {
        let paths = VaultBootstrapPaths(directory: try temporaryDirectory())
        try FileManager.default.copyItem(at: fixture("library.db"), to: paths.currentDatabase)
        return (paths, MemoryAppKeyStore(appKey: try Data(contentsOf: fixture("library.key"))))
    }

    func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AskKeyAdoption-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func identifiers(_ store: VaultStore) throws -> [String] {
        try store.db.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") }
    }

    func allDataRows(_ source: URL) throws -> [String: [Row]] {
        try CurrentLibrarySnapshot.withCopy(of: source) { snapshot in
            let database = try DatabaseQueue(path: snapshot.path)
            defer { try? database.close() }
            return try database.read { db in
                // The empty sync tables 0004 adds are checked in CurrentLibraryAdoptionTests+Sync.
                let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' AND name NOT GLOB 'sync_*' AND name != 'grdb_migrations' ORDER BY name")
                return try Dictionary(uniqueKeysWithValues: tables.map { table in
                    // Compare every field except the metadata/tag pair and
                    // completion marker; migration tests verify those changes.
                    let columns = try db.columns(in: table).map(\.name)
                        .filter { table != "credentials" || !["encrypted_component_metadata", "authentication_tag"].contains($0) }
                        .map(\.quotedDatabaseIdentifier).joined(separator: ", ")
                    let predicate = table == "config" ? " WHERE key != '\(VaultStore.componentMetadataCompletionKey)'" : ""
                    return (table, try Row.fetchAll(db, sql: "SELECT \(columns) FROM \"\(table)\"\(predicate) ORDER BY rowid"))
                })
            }
        }
    }

    func verifyManifest(store: VaultStore, key: SymmetricKey, directory: URL,
                                legacyRowsKept: Bool = false) throws {
        let manifest = try JSONDecoder().decode(V15Manifest.self, from: Data(contentsOf: fixture("manifest.json")))
        let deliveries = try FileDeliveryManager(rootURL: directory.appendingPathComponent("deliveries"))
        let clock = now
        let vault = Vault(store: store, key: key, now: { clock },
                          approvalRequests: BrokerApprovalStateMachine(clock: { clock }, authenticate: { _ in true }),
                          fileDeliveryManager: deliveries)
        defer { vault.lock(); deliveries.cleanupAll() }
        try vault.beginManagementSession(using: .allow)
        let active = try vault.listTextCredentials()
        let credentials = try (active + vault.listRecycledTextCredentials()).map {
            V15Credential(id: $0.id, name: $0.name, kind: $0.payloadKind.rawValue,
                          permission: $0.permission.rawValue, group: $0.groupName, trashed: $0.deletedAt != nil,
                          expiry: $0.expiresAt.map { ISO8601DateFormatter().string(from: $0) })
        }.sorted { $0.name < $1.name }
        XCTAssertEqual(credentials, manifest.credentials)
        // Opening deletes the legacy stored-group row unread, so only groups
        // with members remain.
        XCTAssertEqual(try vault.listCredentialGroups(),
                       manifest.groups.filter { group in manifest.credentials.contains { $0.group == group } })
        XCTAssertEqual(try vault.listCredentialAccessRecords().sorted { $0.result.rawValue < $1.result.rawValue },
                       manifest.accessRecords)
        XCTAssertNil(try store.configValue(key: CredentialGroupsConfig.legacyKey))
        // The config table gains the completion marker and loses the legacy group row.
        try store.db.read { db in
            for (table, count) in manifest.rowCounts {
                if CurrentLibrarySchema.legacyTables.contains(table) {
                    XCTAssertEqual(try db.tableExists(table), legacyRowsKept, table)
                    if legacyRowsKept { XCTAssertGreaterThanOrEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\"") ?? -1, count, table) }
                    continue
                }
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\""),
                               table == "grdb_migrations" ? Self.currentIdentifiers.count : count, table)
            }
            let writes = try Row.fetchAll(db, sql: "SELECT * FROM agent_write_operations ORDER BY operation_id").map { row in
                V15Write(operationID: row["operation_id"], credentialID: row["credential_id"],
                         operation: row["operation"], requestID: row["request_id"],
                         payloadDigest: row["payload_digest"], capabilityDigest: row["capability_digest"],
                         resultDigest: row["result_digest"], committedAt: row["committed_at"])
            }
            XCTAssertEqual(writes, manifest.writeOperations)
        }
        try verifyCompletedComponentMetadata(store: store, key: key, vault: vault)
        for credential in active {
            let item = try vault.revealTextCredential(id: credential.id, using: .allow)
            XCTAssertTrue(item.privateNotes?.hasPrefix("SYNTHETIC-") == true)
            if item.payloadKind == .text {
                let expected = item.name == "SYNTHETIC-Text-1" ? "SYNTHETIC-Agent-Modified-Value"
                    : "SYNTHETIC-Value-\(item.name.suffix(1))"
                XCTAssertEqual(item.value, expected)
            } else {
                XCTAssertTrue(try XCTUnwrap(item.originalFilename).hasPrefix("SYNTHETIC-"))
                let bytes = try XCTUnwrap(item.fileBytes)
                XCTAssertEqual(bytes.count, item.byteSize)
                XCTAssertEqual(item.contentDigest, Data(SHA256.hash(data: bytes)).map { String(format: "%02x", $0) }.joined())
                if item.name == "SYNTHETIC-Binary-File" {
                    XCTAssertEqual(bytes, Data("SYNTHETIC-Binary-Receipt".utf8) + Data([0, 1, 2, 3, 255, 128]))
                } else {
                    XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("-----BEGIN PRIVATE KEY-----"))
                }
            }
        }
        let allFields = try XCTUnwrap(active.first { $0.name == "SYNTHETIC-Text-2" })
        let revealed = try vault.revealTextCredential(id: allFields.id, using: .allow)
        XCTAssertEqual(revealed.usageInstructions, "SYNTHETIC-Usage-2")
        XCTAssertEqual(revealed.privateNotes, "SYNTHETIC-Notes-2")
        XCTAssertEqual(revealed.environmentVariable, "SYNTHETIC_ENV_ALL_FIELDS")
        XCTAssertEqual(try store.fetchRecycledCredentials().map { try VaultCrypto.decrypt($0.encryptedPayload, using: key) },
                       ["SYNTHETIC-Trashed-Value"])
    }
}

private struct V15Manifest: Decodable {
    let rowCounts: [String: Int]
    let credentials: [V15Credential]
    let groups: [String]
    let accessRecords: [CredentialAccessEvent]
    let writeOperations: [V15Write]
}

private struct V15Credential: Decodable, Equatable {
    let id: String
    let name: String
    let kind: String
    let permission: String
    let group: String?
    let trashed: Bool
    let expiry: String?
}

private struct V15Write: Decodable, Equatable {
    let operationID: String
    let credentialID: String
    let operation: String
    let requestID: String
    let payloadDigest: String
    let capabilityDigest: String
    let resultDigest: String?
    let committedAt: String
}
