import AskKeyDevices
import Foundation
import GRDB

/// What saving a version built here does to the server's record of its item (credential-sync spec → Transport seam).
package enum SyncSendTarget: Equatable, Sendable {
    /// CloudKit has no record of the item that this Mac knows of, so the save creates one.
    case new
    /// It replaces the record with these system fields, whose version it covers.
    case replacing(systemFields: Data)
    /// The record this Mac last saw may be one that the version does not cover, so it is read by name first.
    case unread
}

/// A version in the send queue, without its bytes, which may be 32 MiB.
package struct SyncQueuedSend: Equatable, Sendable {
    package let itemID: SyncID
    package let digest: SyncDigest
    /// The size of its sealed record.
    package let byteCount: Int
    /// A deletion, or a version stricter than one that the other Macs have or may have: the second class of the send order.
    package let restricts: Bool
    /// All that a frozen Mac sends.
    package let restrictionOnly: Bool
    package let target: SyncSendTarget
    /// It saves a version that CloudKit has had again (`Repair.swift`). It is no change of this Mac's.
    package var isRepair = false
    /// The same, of a record that is as it should be, but under an older epoch (`Rewrap.swift`).
    package var isRewrap = false

    package var name: SyncRecordName { .item(itemID) }
    package var usesAsset: Bool { SyncSealing.usesAsset(sealedCount: byteCount) }
}

/// The send queue (credential-sync spec → Sending → Send order). What the queue says holds for one batch: everything is
/// asked again at the handover, because a decision, a deletion or an arrival may have changed the item since.
extension Vault {
    /// What may be sent now under `epoch`, in the order it goes: deletions and restrictions, then the rest, the smallest
    /// first in each. It opens one row at a time. An item of which a row does not open is left out (`syncOutboundStatus`),
    /// and so is a version that another admission of this Mac signed, which no other Mac would take.
    package func syncSendQueue(as admission: SyncDigest, under epoch: UInt32) throws -> [SyncQueuedSend] {
        try store.readSyncTables { tables in
            let failing = try tables.applyFailures()
            var queue: [SyncQueuedSend] = []
            for sequence in try tables.outboundSequences() {
                try autoreleasepool {
                    let queued: SyncQueuedSend?? = try tables.ifReadable {
                        guard let built = try tables.outboundRow(sequence)?.payload.built else { return nil }
                        return try tables.queuedSend(built, as: admission, under: epoch, failing: failing)
                    }
                    if case .some(.some(let send)) = queued { queue.append(send) }
                }
            }
            return queue.sorted {
                ($0.restricts ? 0 : 1, $0.byteCount, $0.itemID) < ($1.restricts ? 0 : 1, $1.byteCount, $1.itemID)
            }
        }
    }

    /// The version that awaits confirmation, if it still is the one with this digest.
    package func syncBuiltVersion(itemID: SyncID, digest: SyncDigest) throws -> SyncItemVersion? {
        try store.readSyncTables { try $0.builtVersion(itemID)?.value.version() }.flatMap { $0.digest == digest ? $0 : nil }
    }

    /// The last step before the transport takes a batch, sealed under `epoch`, in one transaction: returns the items whose
    /// version may still go, and counts the values of these as published from here on (credential-sync spec → Sending →
    /// Unconfirmed versions). Every departure recorded here that could read one lists it, and one recorded later finds the
    /// version marked. The hour of each repair begins at `now`.
    package func handOverSyncVersions(_ sends: [SyncQueuedSend], under epoch: UInt32, at now: Date) throws -> Set<SyncID> {
        try store.writeSyncTables { tables in
            let failing = try tables.applyFailures()
            var wanted = Set<SyncID>()
            for send in sends {
                let isWanted = try tables.ifReadable {
                    try send.isRepair ? tables.handOverRepair(send, under: epoch, at: now)
                        : tables.handOver(send, under: epoch, failing: failing)
                }
                if isWanted == true { wanted.insert(send.itemID) }
            }
            return wanted
        }
    }

    /// CloudKit refused the record of this version for its size, sent alone. It is not sent again, and shows as not synced.
    package func refuseSyncVersion(itemID: SyncID, digest: SyncDigest) throws {
        try store.writeSyncTables { tables in
            guard let queued = try tables.builtVersion(itemID), try queued.value.version().digest == digest else { return }
            var built = queued.value
            built.refused = true
            try tables.saveOutbound(SyncOutboundPayload(built: built), itemID, at: queued.sequence)
        }
    }

    /// CloudKit no longer has the record that a save of the item was to replace, whichever that was: the next one creates it.
    package func forgetSyncServerRecord(itemID: SyncID) throws {
        try store.writeSyncTables { try $0.forgetServerRecord(itemID) }
    }
}

extension SyncTables {
    fileprivate func queuedSend(_ built: SyncBuiltVersion, as admission: SyncDigest, under epoch: UInt32,
                                failing: [String: Int]) throws -> SyncQueuedSend? {
        let version = try built.version()
        guard version.writerAdmission == admission, try mayBeSent(built, version, failing: failing) else { return nil }
        return SyncQueuedSend(itemID: version.itemID, digest: version.digest,
                              byteCount: SyncWriterCap.sealedCount(innerCount: built.bytes.count),
                              restricts: try restricts(SyncVersionLimits(version), original: version.originID ?? version.itemID,
                                                       unconfirmed: built.replaced ?? []),
                              restrictionOnly: built.restrictionOnly, target: try target(of: version, under: epoch))
    }

    /// What the save replaces. A record set aside that the person ignored is replaced as it is. Otherwise the version must
    /// dominate the record's, or be the same one under a newer wrap epoch: a save over anything else would destroy it.
    private func target(of version: SyncItemVersion, under epoch: UInt32) throws -> SyncSendTarget {
        if let marker = try setAsideRecord(SyncRecordName.item(version.itemID).text) {
            return marker.systemFields.map { .replacing(systemFields: $0) } ?? .unread
        }
        guard let server = try itemRecord(version.itemID)?.payload.server else { return .new }
        let covers = try version.digest.rawValue == server.version.digest ? epoch > server.wrapEpoch
            : version.vector.compare(server.version.vector()) == .dominates
        return covers ? .replacing(systemFields: server.systemFields) : .unread
    }

    /// Whether the version may still go. If so, it counts as published from here on.
    fileprivate func handOver(_ send: SyncQueuedSend, under epoch: UInt32, failing: [String: Int]) throws -> Bool {
        guard let queued = try builtVersion(send.itemID), case let version = try queued.value.version(), version.digest == send.digest,
              try mayBeSent(queued.value, version, failing: failing) else { return false }
        try recordConfirmedExposureValues(of: version)
        var built = queued.value
        built.handedOver = true
        if built.sentEpochs?.contains(epoch) != true { built.sentEpochs = (built.sentEpochs ?? []) + [epoch] }
        guard built != queued.value else { return true }
        try saveOutbound(SyncOutboundPayload(built: built), send.itemID, at: queued.sequence)
        return true
    }

    /// Whether nothing here is this library's: the version this Mac has of the item is an earlier library's, and no change
    /// has been recorded since. A Hide intent or a conflict that it left is not published into this one. It is a second
    /// guard, because becoming a member clears such records.
    func isLeftOver(_ record: SyncItemRecord) throws -> Bool {
        guard let library = try boundLibraryID(), let applied = try record.payload.applied?.version(),
              applied.libraryID != library else { return false }
        return try pendingIntent(record.itemID) == nil
    }
}
