import AskKeyDevices
import Foundation
import GRDB

package enum SyncRestoreError: Error, Equatable, Sendable {
    /// This Mac is in a library, or founds or joins one.
    case inLibrary
    /// The library has no credential that can be restored, and nothing replaces what is here with nothing.
    case nothingToRestore
}

/// The stage of a restore (credential-sync spec → Local storage): `sync_inbound`, as for a member, but only while this Mac
/// is in no library. The next scan, or the next binding, clears what one that was cut off left. A restore stores nothing
/// else before its commit.
extension Vault {
    package func isInSyncLibrary() throws -> Bool { try store.readSyncTables { try $0.isInLibrary() } }

    /// A scan reads the whole zone, so what an earlier one staged goes first.
    package func clearSyncRestoreStage() throws { try writeRestoreStage { _ = try $0.delete(.inbound) } }

    /// What a scan reports as deleted changed while it ran. It takes back nothing that this Mac can still open.
    package func stageSyncRestore(_ records: [SyncFetchedRecord]) throws {
        try writeRestoreStage { tables in for record in records { try tables.stage(record) } }
    }

    /// Every staged row, by record name in ASCII order and then in fetch order.
    package func syncRestoreRows() throws -> [SyncStagedRow] {
        try readRestoreStage { try $0.stagedRows(orderedBy: #""record_name", "sequence""#) }
    }

    package func syncRestoreRecord(_ row: SyncStagedRow) throws -> SyncFetchedRecord {
        guard let record = try readRestoreStage({ try $0.stagedRecord(row) }).record else {
            throw SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue)
        }
        return record
    }

    private func readRestoreStage<T>(_ body: (SyncTables) throws -> T) throws -> T {
        try store.readSyncTables { tables in
            try tables.requireNoLibrary()
            return try body(tables)
        }
    }

    private func writeRestoreStage(_ body: (SyncTables) throws -> Void) throws {
        try writeSyncTables { tables in
            try tables.requireNoLibrary()
            try body(tables)
        }
    }
}

extension SyncTables {
    /// Also while the binding is one that this reader does not know.
    func isInLibrary() throws -> Bool {
        guard let stored = try state(.binding) else { return false }
        return (try? SyncBindingPayload(encoded: stored))?.hasEnded != true
    }

    func requireNoLibrary() throws { if try isInLibrary() { throw SyncRestoreError.inLibrary } }
}
