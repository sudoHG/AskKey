import AskKeyDevices
import Foundation
import GRDB

/// Since when a credential is in the Recycle Bin of this Mac, and which Mac put it there.
package struct SyncRecycledCredential: Equatable, Sendable {
    package let credentialID: String
    /// When its 30 days began, as `purgeRecycledCredentials` counts them: by this Mac's own clock, so a credential that was
    /// deleted on another Mac begins them when that arrived here.
    package let since: Date
    /// The other Mac whose change it was; nil for a credential that was deleted here, or once its event is gone.
    package let deletedBy: DeviceID?
    /// What that Mac is called; nil if this Mac never read it.
    package let macName: String?
}

extension Vault {
    /// Every credential in the Recycle Bin, by its ID. One whose clock does not open is left out, since nothing else says
    /// when its days began.
    package func syncRecycledCredentials() throws -> [SyncRecycledCredential] {
        let store = try store, now = currentDate
        return try store.db.read { db in
            let recycled = try Row.fetchAll(db, sql: """
                SELECT "id", "deleted_at" FROM "credentials" WHERE "deleted_at" IS NOT NULL ORDER BY "id"
                """)
            // Before 0004 there is no other clock, and nothing came from another Mac.
            let tables = try store.syncTables(in: db)
            let events = try tables?.events(now: now) ?? [], macs = try tables?.memberList() ?? SyncMemberList()
            return try recycled.compactMap { row in
                let id: String = row["id"], deletedAt: String = row["deleted_at"]
                var began = deletedAt
                if let tables {
                    guard let clock = try tables.ifReadable({ try tables.recycleClock(credentialID: id) }) else { return nil }
                    began = clock ?? deletedAt
                }
                guard let since = sharedDateFormatter.date(from: began) else { return nil }
                // The clock and the event of one apply have the same time, but the clock is stored to the second.
                let event = events.first { event in
                    event.credentialID == id && !event.changes.isDisjoint(with: [.recycled, .deleted])
                        && sharedDateFormatter.string(from: event.appliedAt) == began
                }
                return SyncRecycledCredential(credentialID: id, since: since, deletedBy: event.flatMap { DeviceID(rawValue: $0.writerDevice) },
                                              macName: event.flatMap { SyncDigest(rawValue: $0.writerAdmission) }.flatMap(macs.name))
            }
        }
    }
}
