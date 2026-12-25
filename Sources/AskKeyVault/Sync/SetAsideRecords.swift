import AskKeyDevices
import Foundation
import GRDB

/// A record set aside (credential-sync spec → Local storage, `sync_set_aside`: "records that did not open or
/// verify, and whether the person chose Ignore"): one that did not open, verify or match its name. Its
/// CloudKit system fields are kept, so a send that Ignore releases saves over exactly that record.
package struct SyncSetAsideRecord: Codable, Equatable, Sendable {
    package let recordName: String
    package let systemFields: Data?
    /// The person chose Ignore…: a send waiting on it may save over it, and repair treats it as missing.
    package var ignored: Bool

    package init(recordName: String, systemFields: Data?, ignored: Bool = false) {
        self.recordName = recordName
        self.systemFields = systemFields
        self.ignored = ignored
    }
}

package enum SyncSetAsideCopy {
    /// The system authentication reason for Ignore….
    package static let ignoreReason = "ignore records that couldn't be opened"
}

/// Set-aside records and Ignore (credential-sync spec → Receiving, step 4; Holds: "A send that meets a set-aside
/// record waits until Ignore…, after system authentication, saves it over that record"; Sending → Repair: "An
/// ignored set-aside record is repaired like a missing one"). Nothing here changes a credential: a set-aside
/// record never applies, and Ignore only releases what waits on it.
extension Vault {
    /// Keeps the records the receiver set aside. The same record again keeps the person's Ignore; one under the
    /// same name with other system fields is another record, which needs Ignore again.
    package func setSyncRecordsAside(_ records: [SyncSetAsideRecord]) throws {
        try store.writeSyncTables { tables in
            for record in records { try tables.mergeSetAside(record) }
        }
    }

    /// A record under one of these names opened and verified since: it is not set aside any more. An item
    /// that applies does this itself.
    package func clearSyncSetAside(recordNames: [String]) throws {
        try store.writeSyncTables { tables in
            for name in recordNames { try tables.deleteSetAside(name) }
        }
    }

    /// The records set aside whose marker opens, by name: the notice counts those not ignored.
    package func syncSetAsideRecords() throws -> [SyncSetAsideRecord] {
        try store.readSyncTables { try $0.setAsideRecords() }
    }

    /// Ignore…: needs the management session and fresh system authentication. Every record set aside now is
    /// ignored, so the sends waiting on them may save over them. Returns their names. A marker that does not open says no
    /// more than the name. It gives way to an ignored one without system fields, so the next send reads that record by name
    /// first, and what is there then needs Ignore… once more.
    @discardableResult
    package func ignoreSyncSetAsideRecords(using authenticator: ManagementAuthenticator) throws -> [String] {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncSetAsideCopy.ignoreReason)
        _ = try requireKey()
        return try store.writeSyncTables { tables in
            var names: [String] = []
            for row in try tables.scannedRows(.setAside) {
                guard let name = String.fromDatabaseValue(row.columns[0]) else { continue }
                var record = row.opened.flatMap { try? SyncTables.setAside($0) } ?? SyncSetAsideRecord(recordName: name, systemFields: nil)
                if record.ignored { continue }
                record.ignored = true
                try tables.saveSetAside(record)
                names.append(record.recordName)
            }
            if !names.isEmpty { tables.noteChange() }
            return names
        }
    }
}

extension SyncTables {
    func setAsideRecord(_ name: String) throws -> SyncSetAsideRecord? {
        try row(.setAside, where: ["record_name": name]).map(Self.setAside)
    }

    func setAsideRecords() throws -> [SyncSetAsideRecord] {
        try scannedRows(.setAside).compactMap { $0.opened.flatMap { try? Self.setAside($0) } }
    }

    /// Sets `record` aside. The same record again, under the same name with the same system fields, keeps the
    /// person's Ignore; one with other system fields is another record, which needs Ignore again. So does one whose
    /// stored row does not open, which this replaces: otherwise it would stop every pass that sets it aside.
    func mergeSetAside(_ record: SyncSetAsideRecord) throws {
        var stored = record
        do {
            if let existing = try setAsideRecord(record.recordName), existing.systemFields == record.systemFields {
                stored.ignored = existing.ignored || record.ignored
            }
        } catch SyncStorageError.rowRefused(table: SyncTable.setAside.rawValue) {}
        try saveSetAside(stored)
    }

    func saveSetAside(_ record: SyncSetAsideRecord) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.setAside, [record.recordName], payload: try encoder.encode(record))
    }

    func deleteSetAside(_ name: String) throws {
        try delete(.setAside, where: ["record_name": name])
    }

    fileprivate static func setAside(_ row: SyncStoredRow) throws -> SyncSetAsideRecord {
        guard case .string(let name) = row.columns[0].storage,
              let record = try? PropertyListDecoder().decode(SyncSetAsideRecord.self, from: row.payload),
              record.recordName == name else {
            throw SyncStorageError.rowRefused(table: SyncTable.setAside.rawValue)
        }
        return record
    }
}
