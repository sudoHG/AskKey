import AskKeyDevices
import Foundation
import GRDB

/// One remote change this Mac applied to a credential (credential-sync spec → Local storage,
/// `sync_events`; ADR 0017 → Receiving a version): which Mac, which credential, what kind of
/// change and when. At most 256 are kept, for 90 days, like access records.
package struct SyncEvent: Codable, Equatable, Sendable {
    package struct Changes: OptionSet, Codable, Hashable, Sendable {
        package let rawValue: UInt16
        package init(rawValue: UInt16) { self.rawValue = rawValue }

        /// A version created the credential here.
        package static let created = Changes(rawValue: 1 << 0)
        /// A version replaced the credential's content.
        package static let updated = Changes(rawValue: 1 << 1)
        package static let permission = Changes(rawValue: 1 << 2)
        package static let recycled = Changes(rawValue: 1 << 3)
        package static let restored = Changes(rawValue: 1 << 4)
        package static let expiry = Changes(rawValue: 1 << 5)
        /// A tombstone applied.
        package static let deleted = Changes(rawValue: 1 << 6)
        /// A concurrent version or a branch opened or updated a conflict.
        package static let conflict = Changes(rawValue: 1 << 7)
        /// A version of the credential was held as a name collision.
        package static let collision = Changes(rawValue: 1 << 8)
    }

    package static let retention: TimeInterval = 90 * 24 * 60 * 60

    package let appliedAt: Date
    package let writerDevice: Data
    package let writerAdmission: Data
    package let itemID: Data
    package let credentialID: String
    package let changes: Changes

    init(appliedAt: Date, version: SyncItemVersion, credentialID: String, changes: Changes) {
        self.appliedAt = appliedAt
        writerDevice = version.writerDevice.rawValue
        writerAdmission = version.writerAdmission.rawValue
        itemID = version.itemID.rawValue
        self.credentialID = credentialID
        self.changes = changes
    }

    /// What applying changed between the credential row before (nil when the apply created
    /// it) and after.
    static func changes(before: CredentialRecord?, after: CredentialRecord) -> Changes {
        guard let before else { return .created }
        var changes: Changes = []
        if before.permission != after.permission { changes.insert(.permission) }
        if before.expiresAt != after.expiresAt { changes.insert(.expiry) }
        if before.deletedAt == nil, after.deletedAt != nil { changes.insert(.recycled) }
        if before.deletedAt != nil, after.deletedAt == nil { changes.insert(.restored) }
        return changes
    }
}

extension SyncTables {
    /// Appends an event in the apply's transaction, first dropping events past 90 days, and any that does not open: an old
    /// event is worth no refused change. The table keeps the newest 256 on every write.
    func appendEvent(_ event: SyncEvent) throws {
        let cutoff = event.appliedAt.addingTimeInterval(-SyncEvent.retention)
        for row in try scannedRows(.events) {
            if let stored = row.opened.flatMap(Self.event), stored.appliedAt >= cutoff { continue }
            try delete(.events, where: ["sequence": row.columns[0]])
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try append(.events, payload: try encoder.encode(event))
    }

    /// The events newer than 90 days before `now` that open, newest first.
    package func events(now: Date) throws -> [SyncEvent] {
        let cutoff = now.addingTimeInterval(-SyncEvent.retention)
        return try scannedRows(.events).compactMap { $0.opened.flatMap(Self.event) }.filter { $0.appliedAt >= cutoff }.reversed()
    }

    private static func event(_ row: SyncStoredRow) -> SyncEvent? {
        try? PropertyListDecoder().decode(SyncEvent.self, from: row.payload)
    }
}

extension Vault {
    /// The remote changes this Mac applied, newest first.
    package func syncEvents() throws -> [SyncEvent] {
        let now = currentDate
        return try store.readSyncTables { try $0.events(now: now) }
    }
}
