import AskKeyDevices
import Foundation
import GRDB

/// Why a credential's newest change is not on the other Macs yet.
package enum SyncNotSyncedReason: Equatable, Sendable {
    /// Over the writer's cap.
    case tooLarge
    /// Content a reader would refuse, such as supported historical material over today's limits.
    case invalid
    /// CloudKit refused its record for its size.
    case refused
    /// A conflict, a hold, a collision or a record that was set aside waits for the person, and the change with it.
    case awaitsDecision
    /// The last send ended at its deadline, and CloudKit may or may not have it.
    case timedOut
}

/// What waits to be sent, from the stored rows alone. No damaged row hides the rest.
package struct SyncOutboundStatus: Equatable, Sendable {
    /// The items with a change or a version of this Mac's that CloudKit has not confirmed, or with a decision whose cleanup
    /// is still to be built.
    package var waiting: Set<SyncID> = []
    /// How many of this library's credentials and groups CloudKit has in some version of this Mac's or another's, and how
    /// many there are, without the deleted ones: the progress of a founder's upload.
    package var confirmedCount = 0
    package var itemCount = 0
    /// By credential ID. Its restrictions may be published all the same.
    package var notSynced: [String: SyncNotSyncedReason] = [:]
    /// The rows of the queue that do not open. What they held is not sent, and nothing else says so.
    package var unreadableCount = 0
}

extension Vault {
    /// `writer` is this Mac's device, whose entry a version may have to add to its vector. It reads one row at a time.
    package func syncOutboundStatus(writer: DeviceID) throws -> SyncOutboundStatus {
        try store.readSyncTables { tables in
            var status = SyncOutboundStatus()
            for sequence in try tables.outboundSequences() {
                try autoreleasepool {
                    guard let payload = try tables.ifReadable({ try tables.outboundRow(sequence) }) else {
                        status.unreadableCount += 1
                        return
                    }
                    guard let (itemID, payload) = payload, try payload.intent != nil || payload.built != nil
                        || tables.ifReadable({ try payload.plan.map(tables.owesCleanup) }) == true else { return }
                    status.waiting.insert(itemID)
                    guard let record = try tables.ifReadable({ try tables.itemRecord(itemID) }) ?? nil,
                          let reason = try tables.ifReadable({ try tables.notSynced(payload, record, writer: writer) }) ?? nil,
                          let credential = try tables.ifReadable({ try tables.credentialID(of: record) }) ?? nil else { return }
                    status.notSynced[credential] = [status.notSynced[credential], reason].compactMap { $0 }.min { $0.rank < $1.rank }
                }
            }
            let library = try tables.boundLibraryID()
            for id in try tables.recordedItems() {
                try autoreleasepool {
                    guard let record = try tables.ifReadable({ try tables.itemRecord(id) }) ?? nil,
                          record.kind != .branch, record.payload.deleted != true else { return }
                    let applied = try tables.ifReadable { try record.payload.applied?.version() } ?? nil
                    if let applied, try tables.ifReadable({ try SyncItemContent(applied).isGone }) == true { return }
                    let isConfirmed = applied.map { $0.libraryID == library } ?? false
                    if isConfirmed { status.confirmedCount += 1 }
                    if isConfirmed || status.waiting.contains(id) { status.itemCount += 1 }
                }
            }
            return status
        }
    }

    /// The credentials that these items carry a change of: their own, or for a branch its original's.
    package func syncCredentialIDs(of itemIDs: [SyncID]) throws -> [String] {
        try store.readSyncTables { tables in
            try itemIDs.compactMap { id in
                try tables.ifReadable { try tables.itemRecord(id).flatMap { try tables.credentialID(of: $0) } } ?? nil
            }
        }
    }
}

private extension SyncItemContent {
    /// A deleted credential or group, of which nothing is left to upload.
    var isGone: Bool {
        switch self {
        case .tombstone, .group(_, present: false): true
        case .credential, .group, .newer: false
        }
    }
}

private extension SyncNotSyncedReason {
    /// Which one is said of a credential that has two.
    var rank: Int {
        switch self {
        case .refused: 0
        case .invalid, .tooLarge: 1
        case .awaitsDecision: 2
        case .timedOut: 3
        }
    }
}

extension SyncTables {
    /// What a row of the queue holds for an item of this library; nil for a statement, and for another library's.
    func outboundRow(_ sequence: Int64) throws -> (itemID: SyncID, payload: SyncOutboundPayload)? {
        guard let row = try row(.outbound, where: ["sequence": sequence]), case .string(let name) = row.columns[1].storage,
              case .item(let itemID)? = SyncRecordName(text: name) else { return nil }
        return try ofThisLibrary([Self.queued(row)]).first.map { (itemID, $0.value) }
    }

    fileprivate func credentialID(of record: SyncItemRecord) throws -> String? {
        if record.kind != .branch { return record.credentialID }
        return try branchOrigin(record).flatMap { try itemRecord($0)?.credentialID }
    }

    /// Why this row goes nowhere by itself; nil when it is only waiting for its turn.
    fileprivate func notSynced(_ payload: SyncOutboundPayload, _ record: SyncItemRecord, writer: DeviceID) throws -> SyncNotSyncedReason? {
        if let built = payload.built {
            if built.refused == true { return .refused }
            let waits = try holdsBack(.setAside(recordName: SyncRecordName.item(record.itemID).text), itemID: record.itemID)
                || built.waiting.map { try holdsBack($0, itemID: record.itemID) } == true
            return waits ? .awaitsDecision : nil
        }
        guard let intent = payload.intent, intent.kind == SyncItemKind.credential.rawValue else { return nil }
        if intent.action != .delete, let content = try encodedContent(intent, record: record) {
            if !Self.isValidContent(content) { return .invalid }
            let count = SyncWriterCap.vectorCount(base: try intent.base?.vector(), writer: writer)
            if !SyncWriterCap.fits(vectorCount: count, contentCount: content.count) { return .tooLarge }
        }
        return try hasOpenDecision(record) ? .awaitsDecision : nil
    }
}
