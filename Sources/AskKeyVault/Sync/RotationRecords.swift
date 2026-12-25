import AskKeyDevices
import Foundation
import GRDB

/// What the stored rows say about the epochs that wrap the library's records in CloudKit.
package struct SyncWrapEpochs: Equatable, Sendable {
    /// Those of the item records, and of every record that waits here or that this Mac has built and not seen confirmed.
    package var items: Set<UInt32> = []
    /// Of each last head read, by admission.
    package var heads: [SyncDigest: UInt32] = [:]
    /// Of the heads that this Mac has sent since its last one read, by admission: its record may be under any of them.
    package var sentHeads: [SyncDigest: [UInt32]] = [:]
    /// Nothing here stands for a record without saying its epoch. Otherwise that may be any.
    package var isCertain = true
}

/// What a Remove or a Rotate derives from the library (credential-sync spec → Membership statements → Departed entries, New
/// epochs). Both only read, the items one at a time, since the versions of one may be of 32 MiB. The held rows and the
/// versions built here are read all at once (T18).
extension Vault {
    /// The versions written by `admissions`, whose departure a statement is about to list: those that this Mac applied and
    /// that were eligible just before, and those a final head names that this Mac verified and keeps for the person, as a
    /// conflict side, a collision or in a newer format (Correction C4). `eligibility` is that of the chain which the
    /// statement follows. There a leaver's applied version that its final head does not name is staged, and one held since
    /// an earlier departure is held. A row that does not open lists nothing.
    package func syncDepartedVersions(of admissions: Set<SyncDigest>,
                                      eligibility: SyncEligibility) throws -> Set<SyncStatement.DepartedVersion> {
        guard !admissions.isEmpty else { return [] }
        return try store.readSyncTables { tables in
            var listed = Set<SyncStatement.DepartedVersion>()
            func list(_ stored: SyncStoredVersion, isApplied: Bool) throws {
                try tables.ifReadable {
                    let version = try stored.version()
                    guard admissions.contains(version.writerAdmission) else { return }
                    switch eligibility.verdict(for: version, wrapEpoch: stored.wrapEpoch) {
                    case .eligible(.finalHead): break
                    case .eligible, .staged: guard isApplied else { return }
                    case .held, .setAside: return
                    }
                    listed.insert(.init(writerAdmission: version.writerAdmission, itemID: version.itemID, versionDigest: version.digest))
                }
            }
            try tables.forEachRecord { _, record in
                guard let payload = record?.payload else { return }
                for stored in [payload.applied, payload.fallback].compactMap({ $0 }) { try list(stored, isApplied: true) }
                for stored in payload.conflicts ?? [] { try list(stored, isApplied: false) }
            }
            for row in try tables.heldRows() { try list(row.arrival.version, isApplied: false) }
            return listed
        }
    }

    /// The epochs of all that this Mac knows to be in CloudKit, or may be: for each item of `libraryID` the record last seen
    /// there, whether or not the item has a row, the applied version, the open conflict sides, and each epoch that a repair or
    /// a rewrap without an answer has used; every
    /// held version, unless it is decided and the item's record is known; every staged record; and every version built here
    /// that is not confirmed, with each epoch that a send of it, or of one that it replaced, has used.
    ///
    /// Not certain while a row of any of these does not open, or while a record is set aside, because that one keeps no
    /// epoch. A replaced version, which stays as a fallback, is not in CloudKit any more.
    package func syncWrapEpochs(libraryID: SyncID) throws -> SyncWrapEpochs {
        try store.readSyncTables { tables in
            var epochs = SyncWrapEpochs()
            // What an earlier library left has epochs of its own.
            func count(_ stored: SyncStoredVersion) throws {
                if try stored.version().libraryID == libraryID { epochs.items.insert(stored.wrapEpoch) }
            }
            func certain(_ body: () throws -> Void) throws {
                if try tables.ifReadable(body) == nil { epochs.isCertain = false }
            }
            var seen = Set<SyncID>()
            try tables.forEachRecord { id, record in
                guard let payload = record?.payload else { return epochs.isCertain = false }
                try certain {
                    if let server = payload.server, server.library == libraryID.rawValue {
                        epochs.items.insert(server.wrapEpoch)
                        seen.insert(id)
                    }
                    if let repair = payload.repair, repair.library == libraryID.rawValue { epochs.items.formUnion(repair.epochs) }
                    for stored in [payload.applied].compactMap({ $0 }) + (payload.conflicts ?? []) { try count(stored) }
                }
            }
            try certain { epochs.items.formUnion(try tables.unrecordedEpochs().filter { !seen.contains($0.key) }.values) }
            for row in try tables.heldRows() {
                try certain {
                    // Once it is decided only its record counts, which is among those above, or not known.
                    if try !row.arrival.decided || !seen.contains(row.version.itemID) { try count(row.arrival.version) }
                }
            }
            for built in try tables.builtVersions() {
                try certain {
                    guard try built.value.version().libraryID == libraryID else { return }
                    epochs.items.formUnion([built.value.epoch] + (built.value.sentEpochs ?? []))
                }
            }
            if try !tables.unreadableHolds().isEmpty || !tables.refusedOutboundItems().isEmpty { epochs.isCertain = false }
            // Statements, the tip and recovery envelopes name no epoch. A record without a valid name may be anything.
            func hasEpoch(_ name: String) -> Bool {
                switch SyncRecordName(text: name) {
                case .item?, .head?, nil: true
                case .statement?, .recoveryEnvelope?, .tip?: false
                }
            }
            for row in try tables.stagedRows(orderedBy: #""sequence""#) where hasEpoch(row.name) {
                try autoreleasepool {
                    try certain {
                        if let epoch = try tables.stagedRecord(row).record.flatMap({ UInt32(exactly: $0.epoch) }) { epochs.items.insert(epoch) }
                    }
                }
            }
            let setAside = try String.fetchAll(tables.db, sql: #"SELECT "record_name" FROM "sync_set_aside""#)
            if setAside.contains(where: hasEpoch) { epochs.isCertain = false }
            (epochs.heads, epochs.sentHeads) = (try tables.headEpochs(), try tables.sentHeadEpochs())
            return epochs
        }
    }
}

extension SyncTables {
    /// Calls `body` with each `sync_records` row in turn, by its item, and with nil for one that does not open.
    fileprivate func forEachRecord(_ body: (SyncID, SyncItemRecord?) throws -> Void) throws {
        for id in try Data.fetchAll(db, sql: #"SELECT "item_id" FROM "sync_records""#).compactMap(SyncID.init(rawValue:)) {
            try autoreleasepool { try body(id, try ifReadable { try itemRecord(id) } ?? nil) }
        }
    }
}
