import AskKeyDevices
import Foundation
import GRDB

/// Which of the versions that a head lists are here (credential-sync spec → Heads). An item is read once, whichever
/// heads list it, because its versions may be of 32 MiB.
struct SyncItemsHere {
    private struct Item {
        /// The applied version, the conflict sides, the held ones and the one built here that is not confirmed: a member may
        /// have it although this Mac never heard that it was saved.
        var versions: [SyncHead.Version] = []
        var applied: SyncHead.Version?
        /// A closed branch: whatever arrives for it is ignored.
        var isClosed = false
        /// Of a credential that this Mac deleted for good, its own newest version: one that dominates it is dropped. Nil
        /// while the deletion is not built, when nothing does. A head does not say whether what it lists is a tombstone.
        /// That one would apply, but it deletes only what is gone here already.
        var deletion: SyncVersionVector?
    }

    private let tables: SyncTables
    private var items: [SyncID: Item?] = [:]

    init(_ tables: SyncTables) { self.tables = tables }

    /// Whether the listed version is here, or would leave nothing here if it arrived, as Receiving decides. `origin` is the
    /// original that the head names for a branch. Nil when the item's own row does not open, or the original's, which may
    /// cover the branch.
    mutating func has(_ listed: SyncHead.Version, origin: SyncID?) throws -> Bool? {
        guard let item = try item(listed.itemID) else { return nil }
        if item.isClosed || item.versions.contains(where: { $0.covers(listed) }) { return true }
        if let deletion = item.deletion, listed.vector.compare(deletion) == .dominates { return true }
        guard let origin else { return false }
        guard let original = try self.item(origin) else { return nil }
        return original.applied?.vector.compare(listed.vector) == .dominates
    }

    private mutating func item(_ id: SyncID) throws -> Item? {
        if let known = items[id] { return known }
        let item = try autoreleasepool { try read(id) }
        items[id] = .some(item)
        return item
    }

    private func read(_ id: SyncID) throws -> Item? {
        func listing(_ stored: SyncStoredVersion) throws -> SyncHead.Version? {
            try tables.ifReadable { try stored.version() }.map { .init(itemID: id, vector: $0.vector, digest: $0.digest) }
        }
        guard let record = try tables.ifReadable({ try tables.itemRecord(id) }) else { return nil }
        var item = Item()
        if let record {
            item.applied = try record.payload.applied.flatMap(listing)
            item.versions = try [item.applied].compactMap { $0 } + (record.payload.conflicts ?? []).compactMap(listing)
            item.isClosed = record.payload.closed == true
            if let credential = record.credentialID, try !CredentialRecord.exists(tables.db, key: credential),
               case .version(let own)? = try tables.ifReadable({ try tables.ownNewest(record) }) { item.deletion = own.vector }
        }
        item.versions += try tables.heldRows(on: id).compactMap { try listing($0.arrival.version) }
        if let built = try tables.ifReadable({ try tables.builtVersion(id)?.value.version() }) ?? nil {
            item.versions.append(.init(itemID: id, vector: built.vector, digest: built.digest))
        }
        return item
    }
}

private extension SyncHead.Version {
    /// The one listed under the same item is this version or older than it.
    func covers(_ listed: SyncHead.Version) -> Bool {
        switch vector.compare(listed.vector) {
        case .dominates: true
        case .equal: digest == listed.digest
        case .dominated, .concurrent: false
        }
    }
}

extension SyncHead {
    /// The original of each open branch it lists.
    var origins: [SyncID: SyncID] { Dictionary(branches.map { ($0.branchID, $0.originID) }, uniquingKeysWith: { first, _ in first }) }
}
