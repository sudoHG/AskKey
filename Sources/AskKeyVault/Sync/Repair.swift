import AskKeyDevices
import Foundation
import GRDB

/// How often one record is repaired (credential-sync spec → Sending → Repair): at most once in an hour, counted from the
/// handover, however that send ended. Two members, or a server that damages the record at once, never make more of it.
package struct SyncRepairTime: Codable, Equatable, Sendable {
    static let interval: TimeInterval = 3_600

    package private(set) var last: Date
    /// CloudKit has had the repaired record.
    package var hasLanded = false
    /// CloudKit had had it after an earlier one too, and did not keep it.
    package private(set) var isRepeated = false

    /// The next handover, after `previous`.
    init(at now: Date, after previous: SyncRepairTime?) {
        (last, isRepeated) = (now, previous.map { $0.hasLanded || $0.isRepeated } ?? false)
    }

    /// On the wall clock. One that was set back ends the hour, or no repair might follow for as long.
    func isOver(at now: Date) -> Bool { now < last || now >= last + Self.interval }

    /// Whether the record has been damaged again after a repair and its hour. `needsRepair` says how it is now.
    func hasFailed(at now: Date, needsRepair: Bool) -> Bool {
        isOver(at: now) ? needsRepair && (hasLanded || isRepeated) : isRepeated
    }
}

/// This Mac's last repair of an item's record, kept in the item's row.
package struct SyncItemRepair: Codable, Equatable, Sendable {
    package var time: SyncRepairTime
    /// The version that it saved again.
    let version: SyncVersionReference
    let library: Data
    /// The epochs of the repairs since CloudKit was last known to have this version under the newest of them, or a later
    /// one. Its record may be under any of them.
    private(set) var epochs: [UInt32]

    init(_ version: SyncItemVersion, under epoch: UInt32, at now: Date, after previous: SyncItemRepair?) {
        self.version = SyncVersionReference(version)
        library = version.libraryID.rawValue
        time = SyncRepairTime(at: now, after: previous?.time)
        let earlier = previous?.library == library ? previous?.epochs ?? [] : []
        epochs = earlier.contains(epoch) ? earlier : earlier + [epoch]
    }

    /// CloudKit has shown this record of the item, or has said that it saved it.
    mutating func meet(_ server: SyncServerRecord) {
        guard server.library == library, let newest = epochs.max() else { return }
        if server.version.digest == version.digest, server.wrapEpoch >= newest {
            (epochs, time.hasLanded) = ([], true)
        } else if let there = try? server.version.vector(), let own = try? version.vector(), there.compare(own) == .dominates {
            epochs = []
        }
    }
}

/// What is to be repaired.
package struct SyncRepairs: Equatable, Sendable {
    /// Those that may go now.
    package var due: [SyncQueuedSend] = []
    /// All that need it, those of the last hour too.
    package var waitingCount = 0
    /// Those that were damaged again after a repair, which means that the library does not keep its records.
    package var repeatedCount = 0
}

/// Repair of item records (credential-sync spec → Sending → Repair). What needs it follows from the item's row alone, so
/// nothing queues it and a stop loses nothing: CloudKit has no record of the item, or one that the version which this Mac's
/// head lists dominates, or that version under an older epoch than the one recorded here. That version is saved again as
/// it was signed, whoever wrote it. It goes through the send cycle as an entry of its own, never as a change of this Mac's.
extension Vault {
    /// `missing` are the items of which another member has a version that is not here: that one saves its own.
    package func syncRepairs(under epoch: UInt32, except missing: Set<SyncID>, at now: Date) throws -> SyncRepairs {
        try store.readSyncTables { tables in
            var repairs = SyncRepairs()
            for id in try tables.recordedItems() where !missing.contains(id) {
                try autoreleasepool {
                    guard let found = try tables.ifReadable({ () -> (send: SyncQueuedSend?, time: SyncRepairTime?)? in
                        guard let record = try tables.itemRecord(id) else { return nil }
                        return (try tables.repair(of: record, under: epoch), record.payload.repair?.time)
                    }) ?? nil else { return }
                    if let send = found.send {
                        repairs.waitingCount += 1
                        if found.time?.isOver(at: now) ?? true { repairs.due.append(send) }
                    }
                    if found.time?.hasFailed(at: now, needsRepair: found.send != nil) == true { repairs.repeatedCount += 1 }
                }
            }
            repairs.due.sort { ($0.byteCount, $0.itemID) < ($1.byteCount, $1.itemID) }
            return repairs
        }
    }

    /// The records of this library's items that this Mac has seen in CloudKit, each with about its size.
    package func syncSeenItems() throws -> [(SyncRecordName, Int)] {
        try store.readSyncTables { tables in
            let library = try tables.boundLibraryID()?.rawValue
            return try tables.recordedItems().compactMap { id in
                try autoreleasepool { () -> (SyncRecordName, Int)? in
                    guard let payload = try tables.ifReadable({ try tables.itemRecord(id)?.payload }) ?? nil,
                          let server = payload.server, server.library == library else { return nil }
                    return (.item(id), SyncWriterCap.sealedCount(innerCount: payload.applied?.bytes.count ?? 0))
                }
            }
        }
    }

    /// The version that a repair saves again, if it still is the one with this digest.
    package func syncSavedVersion(itemID: SyncID, digest: SyncDigest) throws -> SyncItemVersion? {
        try store.readSyncTables { tables -> SyncItemVersion? in
            guard let library = try tables.boundLibraryID(), let record = try tables.itemRecord(itemID),
                  let version = try tables.savedVersion(of: record, in: library)?.version, version.digest == digest else { return nil }
            return version
        }
    }

    /// CloudKit saved the repaired record, over whatever was set aside under its name.
    package func confirmSyncRepair(itemID: SyncID, wrapEpoch: UInt32, systemFields: Data) throws {
        try store.writeSyncTables { tables in
            guard var record = try tables.itemRecord(itemID), let repair = record.payload.repair else { return }
            record.payload.server = SyncServerRecord(repair, under: wrapEpoch, systemFields: systemFields)
            // As the fetched copy would refresh it (the wrapping rule).
            func rewrapped(_ stored: SyncStoredVersion) throws -> SyncStoredVersion {
                guard try stored.version().digest.rawValue == repair.version.digest, stored.wrapEpoch <= wrapEpoch else { return stored }
                var stored = stored
                (stored.wrapEpoch, stored.systemFields) = (wrapEpoch, systemFields)
                return stored
            }
            record.payload.applied = try record.payload.applied.map(rewrapped)
            record.payload.fallback = try record.payload.fallback.map(rewrapped)
            record.payload.conflicts = try record.payload.conflicts?.map(rewrapped)
            try tables.save(record)
            try tables.deleteSetAside(SyncRecordName.item(itemID).text)
        }
    }
}

extension SyncTables {
    /// The save that repairs the item's record, whether or not its hour is over; nil when it needs none, or must have none:
    /// what this Mac has not taken in is never overwritten, and a version that waits for its confirmation goes itself. What
    /// fails to apply, or has a newer format, keeps its staged copy.
    fileprivate func repair(of record: SyncItemRecord, under epoch: UInt32) throws -> SyncQueuedSend? {
        let itemID = record.itemID, name = SyncRecordName.item(itemID).text
        guard let library = try boundLibraryID(), let (version, wrapEpoch) = try savedVersion(of: record, in: library),
              version.firstEpoch <= epoch, try !hasStaged(name),
              try builtVersion(itemID).map({ $0.value.refused == true }) ?? true, try !hasUndecidedHold(on: itemID) else { return nil }
        // The other side of an open conflict took this version's place in CloudKit, unless this one was built on it.
        for side in try (record.payload.conflicts ?? []).map({ try $0.version() }) where side.digest != version.digest {
            guard version.vector.compare(side.vector) == .dominates else { return nil }
        }
        let marker = try setAsideRecord(name)
        guard marker?.ignored != false else { return nil }
        let server = record.payload.server.flatMap { $0.library == library.rawValue ? $0 : nil }
        if marker == nil, let server {
            // After a choice at a fork, the epoch recorded here may be one that the chain does not have.
            let isDamaged = try version.digest.rawValue == server.version.digest ? server.wrapEpoch < min(wrapEpoch, epoch)
                : version.vector.compare(server.version.vector()) == .dominates
            guard isDamaged else { return nil }
        }
        let fields = marker.map(\.systemFields) ?? server?.systemFields
        return SyncQueuedSend(itemID: itemID, digest: version.digest, byteCount: SyncWriterCap.sealedCount(innerCount: version.bytes.count),
                              restricts: version.contentFormat == SyncItemVersion.tombstoneFormat, restrictionOnly: false,
                              target: fields.map { .replacing(systemFields: $0) } ?? .new, isRepair: true)
    }

    /// One whose row does not open is not decided.
    private func hasUndecidedHold(on itemID: SyncID) throws -> Bool {
        let held = try scannedRows(.held, where: ["item_id": itemID.rawValue]).count
        return try held > 0 && heldRows(on: itemID).count(where: \.arrival.decided) < held
    }

    /// Whether the repair may still go. If so, its hour begins, and its epoch is in use until CloudKit is known to have it.
    func handOverRepair(_ send: SyncQueuedSend, under epoch: UInt32, at now: Date) throws -> Bool {
        guard var record = try itemRecord(send.itemID), record.payload.repair?.time.isOver(at: now) ?? true,
              try repair(of: record, under: epoch) == send,
              let library = try boundLibraryID(), let version = try savedVersion(of: record, in: library)?.version else { return false }
        record.payload.repair = SyncItemRepair(version, under: epoch, at: now, after: record.payload.repair)
        try save(record)
        return true
    }
}
