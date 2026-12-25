import AskKeyDevices
import Foundation
import GRDB

/// Which of the versions that CloudKit has under an older epoch this Mac saves again (credential-sync spec → Sending →
/// Rewraps).
package enum SyncRewraps: Sendable {
    /// The epoch is the first one, or the head that says what its Mac lacks is not here yet.
    case none
    /// This Mac brought the epoch.
    case all
    /// Another member did, and its head under it lists these, which it saves itself.
    case besides([SyncID: SyncHead.Version])

    func include(_ version: SyncItemVersion) -> Bool {
        switch self {
        case .none: return false
        case .all: return true
        case .besides(let listed):
            guard let there = listed[version.itemID] else { return true }
            return there.digest != version.digest && there.vector.compare(version.vector) != .dominates
        }
    }
}

extension Vault {
    /// The items of the bound library whose record was last seen in CloudKit under another epoch than `epoch`, the newest one,
    /// whoever wrapped it. One above it is of a branch of the chain that this Mac has left, and counts as older.
    package func syncItemsNotWrapped(under epoch: UInt32) throws -> Set<SyncID> {
        try store.readSyncTables { tables in
            let library = try tables.boundLibraryID()?.rawValue
            var items = try tables.ifReadable { try tables.unrecordedEpochs() } ?? [:]
            for id in try tables.recordedItems() {
                try autoreleasepool {
                    guard let server = try tables.ifReadable({ try tables.itemRecord(id)?.payload.server }) ?? nil,
                          server.library == library else { return }
                    items[id] = server.wrapEpoch
                }
            }
            return Set(items.filter { $0.value != epoch }.keys)
        }
    }
}

/// The epochs of the records that Receiving processed and that no item row stands for, such as a branch that its original
/// already covers. Nothing else here would say that CloudKit has them, and an epoch that wraps one is in use. An entry stays
/// when the item gets a row, whose own record counts from then on.
extension SyncTables {
    func unrecordedEpochs() throws -> [SyncID: UInt32] {
        guard let stored = try state(.unrecorded) else { return [:] }
        guard let epochs = try? PropertyListDecoder().decode([String: UInt32].self, from: stored) else {
            throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
        }
        return epochs.reduce(into: [:]) { items, entry in
            if case .item(let id)? = SyncRecordName(text: entry.key) { items[id] = entry.value }
        }
    }

    /// Nil once CloudKit has no record of the item. A row that does not open stays, because what it held is lost: it keeps
    /// every epoch in use (`syncWrapEpochs`).
    func noteUnrecorded(_ itemID: SyncID, under epoch: UInt32?) throws {
        guard var epochs = try ifReadable({ try unrecordedEpochs() }), epochs[itemID] != epoch else { return }
        epochs[itemID] = epoch
        let named = Dictionary(uniqueKeysWithValues: epochs.map { (SyncRecordName.item($0).text, $1) })
        try setState(.unrecorded, PropertyListEncoder().encode(named))
    }
}
