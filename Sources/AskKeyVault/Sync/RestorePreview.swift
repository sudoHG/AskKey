import AskKeyDevices
import Foundation
import GRDB

/// The library that a recovery key opens, as one complete scan found it (credential-sync spec → Recovery key, rotation and
/// restore). The records stay staged.
package struct SyncRestoreInventory: Sendable {
    package let library: SyncLibraryInventory
    /// When the last statement was signed.
    package let tipDate: Date
    package let ownDevice: DeviceID
    /// The newest head of each current member, and the final head of each Mac that left with one.
    package let heads: [SyncHead]
    /// The items with a record of which no copy verifies, or that CloudKit could not hand over.
    package let unreadable: Set<SyncID>
    /// The items with a record that only an update opens.
    package let newer: Set<SyncID>
    /// The statements and heads that are missing or do not open, and those that only an update opens.
    package let otherMissing: Int, otherNewer: Int

    package init(library: SyncLibraryInventory, tipDate: Date, ownDevice: DeviceID, heads: [SyncHead], unreadable: Set<SyncID>,
                 newer: Set<SyncID>, otherMissing: Int, otherNewer: Int) {
        (self.library, self.tipDate, self.ownDevice, self.heads) = (library, tipDate, ownDevice, heads)
        (self.unreadable, self.newer) = (unreadable, newer)
        (self.otherMissing, self.otherNewer) = (otherMissing, otherNewer)
    }
}

/// What a restore would do. Printing, interpolating or dumping it shows only the counts.
package struct SyncRestorePreview: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package let libraryID: SyncID
    /// The names of the library's current members, without an earlier entry of this Mac.
    package let members: [String]
    package let lastActivity: Date
    /// The credentials here that go, those in the Recycle Bin included.
    package let credentialsHere: Int
    /// The undecided changes here that end (`Vault.syncDecisionsEnding`).
    package let decisionsEnding: Int
    /// The credentials that come, those for the Recycle Bin and those of an open conflict included.
    package let credentials: Int
    package let openConflicts: Int
    package let missing: Int
    package let needsUpdate: Int
    /// What it was made of.
    package let digests: SyncMergeDigests

    package var description: String {
        "SyncRestorePreview(members: \(members.count), credentialsHere: \(credentialsHere), decisionsEnding: \(decisionsEnding), "
            + "credentials: \(credentials), openConflicts: \(openConflicts), missing: \(missing), needsUpdate: \(needsUpdate))"
    }

    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["summary": description], displayStyle: .struct) }
}

extension Vault {
    /// Changes nothing. It is refused unless this Mac is in no library.
    package func previewSyncRestore(_ inventory: SyncRestoreInventory) throws -> SyncRestorePreview {
        let key = try requireKey()
        return try store.readSyncTables { tables in
            try tables.requireNoLibrary()
            let content = try SyncRestoreContent(inventory, tables), local = try tables.mergeLocalState(vaultKey: key)
            let earlier = try tables.binding()?.admission.flatMap(SyncDigest.init(rawValue:))
            let members = inventory.library.eligibility.state.members
                .filter { $0.card.deviceID != inventory.ownDevice && $0.digest != earlier }
            return SyncRestorePreview(
                libraryID: inventory.library.libraryID, members: members.map(\.member.displayName),
                lastActivity: inventory.heads.map(\.writtenAt).max() ?? inventory.tipDate,
                credentialsHere: local.permissions.count, decisionsEnding: try tables.decisionsEnding(joining: nil),
                credentials: content.credentials, openConflicts: content.openBranches.count,
                missing: content.missing.count + inventory.otherMissing, needsUpdate: content.newer.count + inventory.otherNewer,
                digests: .init(remote: inventory.library.digest, local: local.digest))
        }
    }
}

/// What the library's records are to a restore. It opens one at a time, and keeps no content.
struct SyncRestoreContent {
    /// A version that opened and verified.
    private struct Version {
        let listing: SyncHead.Version
        let originID: SyncID?
        let hasContent: Bool
        /// Nothing more comes from a closed branch: it holds the cleanup, or its original has decided it.
        var isClosed: Bool
        /// It is eligible, and this version of the App can store what it says. Any other is not restored.
        let isValid: Bool
    }

    private var versions: [SyncID: Version] = [:]
    /// The items of which something is not here, and those that only an update restores.
    private(set) var missing: Set<SyncID>, newer: Set<SyncID>
    /// The branches whose conflict nobody has decided, by ascending record name.
    private(set) var openBranches: [SyncID] = []
    private(set) var credentials = 0

    init(_ inventory: SyncRestoreInventory, _ tables: SyncTables) throws {
        (missing, newer) = (inventory.unreadable, inventory.newer)
        for record in inventory.library.records {
            try Task.checkCancellation()
            try autoreleasepool {
                let version = try inventory.library.item(record, tables).version, content = try? SyncItemContent(version)
                guard content != .newer else {
                    newer.insert(record.itemID)
                    return
                }
                let isEligible = if case .eligible = record.verdict { true } else { false }
                let hasContent = if case .credential? = content { true } else { false }
                versions[record.itemID] = Version(
                    listing: .init(itemID: record.itemID, vector: version.vector, digest: version.digest), originID: version.originID,
                    hasContent: hasContent, isClosed: isEligible && version.meaning == .cleanup, isValid: isEligible && content != nil)
            }
        }
        for record in inventory.library.records {
            guard let version = versions[record.itemID], !version.isClosed else { continue }
            // Whatever became of the branch itself.
            guard !isCovered(version.listing, by: version.originID) else {
                versions[record.itemID]?.isClosed = true
                continue
            }
            guard version.isValid else {
                missing.insert(record.itemID)
                continue
            }
            if version.originID != nil { openBranches.append(record.itemID) }
            if version.hasContent { credentials += 1 }
        }
        for head in inventory.heads {
            let origins = head.origins
            for listed in head.versions where !has(listed, origin: origins[listed.itemID]) { missing.insert(listed.itemID) }
        }
        missing.subtract(newer)
    }

    /// The rule of `SyncItemsHere`, for what a restore has.
    private func has(_ listed: SyncHead.Version, origin: SyncID?) -> Bool {
        if let version = versions[listed.itemID], version.isClosed || version.isValid && version.listing.covers(listed) { return true }
        return isCovered(listed, by: origin)
    }

    private func isCovered(_ version: SyncHead.Version, by origin: SyncID?) -> Bool {
        guard let original = origin.flatMap({ versions[$0] }), original.isValid else { return false }
        return original.listing.vector.compare(version.vector) == .dominates
    }
}
