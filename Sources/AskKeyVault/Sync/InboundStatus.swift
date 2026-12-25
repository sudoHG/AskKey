import AskKeyDevices
import Foundation
import GRDB

/// What the stored rows say about sync, for Devices (credential-sync spec → Mac App and copy). No damaged row hides the
/// rest.
package struct SyncStoredStatus: Equatable, Sendable {
    /// When a complete fetch was last applied.
    package var lastSync: Date?
    /// Why content is frozen; nil while it flows, and once the binding has ended.
    package var freeze: SyncFreezeReason?
    /// The records whose apply fails, by name, with how many passes in a row it has.
    package var failures: [String: Int] = [:]
    /// The records set aside that the person has not ignored. A marker that does not open counts as one.
    package var setAsideCount = 0
    /// The versions held here because only a newer Ask Key reads their content.
    package var newerContentCount = 0
    /// The credentials, groups and branches whose own row does not open.
    package var unreadableItems: [SyncUnreadableRecord] = []
    /// The admissions of which the stored head does not open. Their next one replaces it.
    package var unreadableHeads: [SyncDigest] = []
    /// The items with a version held here whose row does not open. It stays out, but the person can decide it only once it
    /// is held anew.
    package var unreadableHolds: [SyncID] = []
    /// The departures whose Credentials to Change do not open.
    package var unreadableDepartureCount = 0
}

/// The payload of the `last-sync` row of `sync_state`.
private struct SyncLastSync: Codable {
    let applied: Date
}

extension Vault {
    package func syncStoredStatus() throws -> SyncStoredStatus {
        try store.readSyncTables { tables in
            var status = SyncStoredStatus()
            status.lastSync = try (tables.ifReadable { try tables.state(.lastSync) } ?? nil)
                .flatMap { try? PropertyListDecoder().decode(SyncLastSync.self, from: $0).applied }
            status.freeze = try tables.ifReadable { try tables.binding().flatMap { $0.isMember ? $0.freeze : nil } } ?? nil
            status.failures = try tables.ifReadable { try tables.applyFailures() } ?? [:]
            status.setAsideCount = try tables.scannedRows(.setAside).count { row in
                let name = String.fromDatabaseValue(row.columns[0])
                return try tables.ifReadable { try name.flatMap(tables.setAsideRecord)?.ignored } != true
            }
            status.newerContentCount = try tables.scannedRows(.held, where: ["reason": SyncHeldReason.newerFormat.rawValue]).count {
                $0.opened.flatMap { try? PropertyListDecoder().decode(SyncHeldArrival.self, from: $0.payload) }?.decided == false
            }
            status.unreadableItems = try tables.scannedRecords().refused
            status.unreadableHeads = try tables.headClaims().refused
            status.unreadableHolds = try tables.unreadableHolds()
            status.unreadableDepartureCount = try tables.departureExposures().missingCount
            return status
        }
    }

    /// A complete fetch has been applied.
    package func saveSyncDate(_ date: Date, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.setState(.lastSync, PropertyListEncoder().encode(SyncLastSync(applied: date)))
        }
    }
}
