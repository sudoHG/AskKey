import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// A sync table row: its plaintext columns in declared order and its opened payload.
package struct SyncStoredRow: Equatable, Sendable {
    package var columns: [DatabaseValue]
    package var payload: Data

    package init(columns: [DatabaseValue], payload: Data) {
        self.columns = columns
        self.payload = payload
    }
}

/// Sealed sync table rows inside one SQLite transaction (credential-sync spec → Local storage).
/// Every `sealed` value is AES-GCM combined under the local table key
/// `K(vaultKey, empty, S("local table key"), 32)`, its plaintext the payload version
/// then the payload, with `AAD = S("local row") ‖ table ‖ 0x00` and, for each plaintext
/// column in declared order, a presence byte (0 for NULL) and `var` of its value:
/// text as UTF-8, integers as `u64`, blobs raw, NULL as nothing. Each payload is
/// authenticated together with the row's plaintext columns, so a row that fails to
/// open, or whose columns changed, is refused.
package struct SyncTables {
    package static let payloadVersion: UInt8 = 1
    /// Applied remote changes kept, like access records. The 90-day age limit
    /// needs the event payload's time and belongs to the task that defines it.
    package static let eventCapacity = 256

    let db: Database
    private let key: SymmetricKey
    private let changes: SyncChangeNotice

    init(_ db: Database, vaultKey: SymmetricKey, changes: SyncChangeNotice) {
        self.db = db
        self.changes = changes
        key = SyncKeys.localTableKey(vaultKey: vaultKey)
    }

    /// This transaction leaves something to send. Whoever sends hears of it once it has committed.
    func noteChange() { changes.announce(after: db) }

    // MARK: Rows

    /// Inserts or replaces the row with these key columns. Other unique
    /// constraints (`sync_records.credential_id`) still refuse a conflict.
    package func save(_ table: SyncTable, _ values: [DatabaseValueConvertible?], payload: Data) throws {
        let columns = try checked(table, values.map { $0?.databaseValue ?? .null })
        let names = table.columns.map(\.name.quotedDatabaseIdentifier)
        let keys = names.prefix(table.keyColumnCount).joined(separator: ", ")
        let updates = (names.dropFirst(table.keyColumnCount) + ["\"sealed\""]).map { "\($0) = excluded.\($0)" }
        let sealed = try seal(table, columns, payload)
        try db.execute(sql: """
            INSERT INTO \(table.rawValue.quotedDatabaseIdentifier) (\((names + ["\"sealed\""]).joined(separator: ", ")))
            VALUES (\(Array(repeating: "?", count: names.count + 1).joined(separator: ", ")))
            ON CONFLICT (\(keys)) DO UPDATE SET \(updates.joined(separator: ", "))
            """, arguments: StatementArguments(columns + [sealed.databaseValue]))
        // Every event write keeps the newest rows only, whichever API wrote it.
        if table == .events {
            try db.execute(sql: """
                DELETE FROM "sync_events" WHERE "sequence" NOT IN
                    (SELECT "sequence" FROM "sync_events" ORDER BY "sequence" DESC LIMIT ?)
                """, arguments: [Self.eventCapacity])
        }
    }

    /// Appends to an `AUTOINCREMENT` table with an explicit sequence, the
    /// current maximum plus one, and returns it.
    @discardableResult
    package func append(_ table: SyncTable, _ values: [DatabaseValueConvertible?] = [], payload: Data) throws -> Int64 {
        precondition(table.isSequenced, "only sync_inbound, sync_outbound and sync_events append")
        let sequence = try Int64.fetchOne(db, sql: """
            SELECT coalesce(max("sequence"), 0) + 1 FROM \(table.rawValue.quotedDatabaseIdentifier)
            """) ?? 1
        try save(table, [sequence] + values, payload: payload)
        return sequence
    }

    /// The rows whose named plaintext columns equal the given values, in key
    /// order; every selected row is opened before it is returned.
    package func rows(_ table: SyncTable, where filter: [String: DatabaseValueConvertible?] = [:]) throws -> [SyncStoredRow] {
        try storedRows(table, where: filter).map { try opened(table, $0) }
    }

    /// `rows`, for a scan one unreadable row must not stop: a row that does not open is named by its plaintext columns
    /// alone. Reading that row by itself still refuses it.
    func scannedRows(_ table: SyncTable, where filter: [String: DatabaseValueConvertible?] = [:]) throws
        -> [(columns: [DatabaseValue], opened: SyncStoredRow?)] {
        try storedRows(table, where: filter).map { stored in
            do {
                return (stored.columns, try opened(table, stored))
            } catch SyncStorageError.rowRefused {
                return (stored.columns, nil)
            }
        }
    }

    /// What `body` returns, or nil when a row it needs does not open, for a step that goes on without it. Any other
    /// error is the storage's and ends the step.
    func ifReadable<T>(_ body: () throws -> T) throws -> T? {
        do { return try body() } catch SyncStorageError.rowRefused { return nil }
    }

    private func storedRows(_ table: SyncTable, where filter: [String: DatabaseValueConvertible?] = [:]) throws
        -> [(columns: [DatabaseValue], sealed: DatabaseValue)] {
        let names = table.columns.map(\.name)
        let (condition, arguments) = try self.condition(table, filter)
        let keys = names.prefix(table.keyColumnCount).map(\.quotedDatabaseIdentifier).joined(separator: ", ")
        return try Row.fetchAll(db, sql: """
            SELECT \((names + ["sealed"]).map(\.quotedDatabaseIdentifier).joined(separator: ", "))
            FROM \(table.rawValue.quotedDatabaseIdentifier)\(condition) ORDER BY \(keys)
            """, arguments: arguments).map { row in
            (names.map { row[$0] as DatabaseValue }, row["sealed"] as DatabaseValue)
        }
    }

    private func opened(_ table: SyncTable, _ stored: (columns: [DatabaseValue], sealed: DatabaseValue)) throws -> SyncStoredRow {
        guard case .blob(let sealed) = stored.sealed.storage else {
            throw SyncStorageError.rowRefused(table: table.rawValue)
        }
        return SyncStoredRow(columns: stored.columns,
                             payload: try open(table, try checked(table, stored.columns), sealed))
    }

    package func row(_ table: SyncTable, where filter: [String: DatabaseValueConvertible?]) throws -> SyncStoredRow? {
        let found = try rows(table, where: filter)
        guard found.count <= 1 else { throw SyncStorageError.rowRefused(table: table.rawValue) }
        return found.first
    }

    /// Deletes the matching rows without opening them; returns how many.
    @discardableResult
    package func delete(_ table: SyncTable, where filter: [String: DatabaseValueConvertible?] = [:]) throws -> Int {
        let (condition, arguments) = try self.condition(table, filter)
        try db.execute(sql: "DELETE FROM \(table.rawValue.quotedDatabaseIdentifier)\(condition)", arguments: arguments)
        return db.changesCount
    }

    // MARK: Sealing

    private func condition(_ table: SyncTable, _ filter: [String: DatabaseValueConvertible?]) throws
        -> (String, StatementArguments) {
        let known = Set(table.columns.map(\.name))
        precondition(filter.keys.allSatisfy(known.contains), "filter on a plaintext column of \(table.rawValue)")
        let terms = filter.keys.sorted()
        guard !terms.isEmpty else { return ("", []) }
        let sql = terms.map { "\($0.quotedDatabaseIdentifier) IS ?" }.joined(separator: " AND ")
        return (" WHERE " + sql, StatementArguments(terms.map { filter[$0]??.databaseValue ?? .null }))
    }

    private func checked(_ table: SyncTable, _ columns: [DatabaseValue]) throws -> [DatabaseValue] {
        guard columns.count == table.columns.count else { throw SyncStorageError.rowRefused(table: table.rawValue) }
        for (value, column) in zip(columns, table.columns) {
            switch (value.storage, column.type) {
            case (.null, _) where column.nullable, (.string, .text), (.int64, .integer), (.blob, .blob): continue
            default: throw SyncStorageError.rowRefused(table: table.rawValue)
            }
        }
        return columns
    }

    private func seal(_ table: SyncTable, _ columns: [DatabaseValue], _ payload: Data) throws -> Data {
        let plaintext = Data([Self.payloadVersion]) + payload
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Self.aad(table, columns))
        guard let combined = box.combined else { throw SyncStorageError.rowRefused(table: table.rawValue) }
        return combined
    }

    private func open(_ table: SyncTable, _ columns: [DatabaseValue], _ sealed: Data) throws -> Data {
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: Self.aad(table, columns)),
              plaintext.first == Self.payloadVersion else {
            throw SyncStorageError.rowRefused(table: table.rawValue)
        }
        return Data(plaintext.dropFirst())
    }

    static func aad(_ table: SyncTable, _ columns: [DatabaseValue]) -> Data {
        var aad = SyncLabel.v1("local row") + Data(table.rawValue.utf8) + Data([0])
        for value in columns {
            let bytes: Data?
            switch value.storage {
            case .null: bytes = nil
            case .int64(let integer): bytes = bigEndian(UInt64(bitPattern: integer))
            case .string(let text): bytes = Data(text.utf8)
            case .blob(let blob): bytes = blob
            case .double: bytes = nil // `checked` refuses a real before any AAD is built
            }
            aad.append(bytes == nil ? 0 : 1)
            aad += bigEndian(UInt32(bytes?.count ?? 0)) + (bytes ?? Data())
        }
        return aad
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

extension VaultStore {
    /// The sync tables in their own read transaction; throws
    /// `SyncStorageError.unavailable` unless the schema is current.
    package func readSyncTables<T>(_ body: (SyncTables) throws -> T) throws -> T {
        let key = try requireCredentialAuthenticationKey()
        return try db.read { try body(requireSyncTables($0, key: key)) }
    }

    package func writeSyncTables<T>(_ body: (SyncTables) throws -> T) throws -> T {
        let key = try requireCredentialAuthenticationKey()
        return try db.write { try body(requireSyncTables($0, key: key)) }
    }

    /// The sync tables inside a caller's transaction, or nil before 0004,
    /// so a credential write and its sync rows commit together.
    func syncTables(in db: Database) throws -> SyncTables? {
        try syncTablesExist(db) ? SyncTables(db, vaultKey: try requireCredentialAuthenticationKey(), changes: syncChanges) : nil
    }

    private func requireSyncTables(_ db: Database, key: SymmetricKey) throws -> SyncTables {
        guard try syncTablesExist(db) else { throw SyncStorageError.unavailable }
        return SyncTables(db, vaultKey: key, changes: syncChanges)
    }
}
