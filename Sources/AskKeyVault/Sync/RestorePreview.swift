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
    /// The names of the library's current members in the order they came, without an earlier entry of this Mac.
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

    /// It says the same as `other` about what goes, what comes and what does not. The names and the time of the last activity
    /// do not count: a Mac that still syncs and changes nothing is no reason to ask again.
    package func isSame(as other: SyncRestorePreview) -> Bool {
        func counts(_ preview: SyncRestorePreview) -> [Int] {
            [preview.credentialsHere, preview.decisionsEnding, preview.credentials, preview.openConflicts, preview.missing, preview.needsUpdate]
        }
        return libraryID == other.libraryID && digests == other.digests && counts(self) == counts(other)
    }

    /// Everything that the library has comes, so nothing is lost with it.
    package var isComplete: Bool { missing == 0 && needsUpdate == 0 }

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
            let content = try SyncRestoreContent(inventory, tables, isCancellable: true), local = try tables.mergeLocalState(vaultKey: key)
            let earlier = try tables.binding()?.admission.flatMap(SyncDigest.init(rawValue:))
            let members = inventory.library.eligibility.state.members
                .filter { $0.card.deviceID != inventory.ownDevice && $0.digest != earlier }.sorted { $0.position < $1.position }
            return SyncRestorePreview(
                libraryID: inventory.library.libraryID, members: members.map(\.member.displayName),
                lastActivity: inventory.heads.map(\.writtenAt).max() ?? inventory.tipDate,
                credentialsHere: local.permissions.count, decisionsEnding: try tables.decisionsEnding(joining: nil),
                credentials: content.credentials.count, openConflicts: content.openBranches.count,
                missing: content.missing.count + inventory.otherMissing, needsUpdate: content.newer.count + inventory.otherNewer,
                digests: .init(remote: inventory.library.digest, local: local.digest))
        }
    }
}

/// What the library's records are to a restore. It opens one at a time, and keeps names and groups, but no other content.
struct SyncRestoreContent {
    /// A credential that comes: an original, or an open branch of `origin`.
    struct Credential {
        let record: SyncMergeRecord
        let origin: SyncID?
        /// The admission of the Mac that wrote it.
        let writer: SyncDigest
        let name: String, group: String?
        let isHidden: Bool
    }

    /// A version that opened and verified.
    private struct Version {
        let listing: SyncHead.Version
        let originID: SyncID?
        let writer: SyncDigest
        /// Of a credential's or a branch's content; nil for a deletion.
        let name: String?, group: String?
        let permission: CredentialPermission?
        /// Nothing more comes from a closed branch: it holds the cleanup, or its original has decided it.
        var isClosed: Bool
        /// It is eligible, and this version of the App can store what it says. Any other is not restored.
        let isValid: Bool
        var hasContent: Bool { permission != nil }
    }

    private var versions: [SyncID: Version] = [:]
    /// The items of which something is not here, and those that only an update restores.
    private(set) var missing: Set<SyncID>, newer: Set<SyncID>
    /// The branches whose conflict nobody has decided, by ascending record name.
    private(set) var openBranches: [SyncID] = []
    /// The originals and then the branches, each by ascending record name.
    private(set) var credentials: [Credential] = []
    /// Those that are there, also without a credential, by ascending record name.
    private(set) var groups: [String] = []

    /// With `isCancellable` it ends early if its task is cancelled.
    init(_ inventory: SyncRestoreInventory, _ tables: SyncTables, isCancellable: Bool) throws {
        (missing, newer) = (inventory.unreadable, inventory.newer)
        for record in inventory.library.records {
            if isCancellable { try Task.checkCancellation() }
            try autoreleasepool {
                let version = try inventory.library.item(record, tables).version, content = try? SyncItemContent(version)
                guard content != .newer else {
                    newer.insert(record.itemID)
                    return
                }
                let isEligible = if case .eligible = record.verdict { true } else { false }
                var credential: BackupSnapshot.Credential?
                if case .credential(let object)? = content { credential = object }
                if case .group(let name, present: true)? = content, isEligible { groups.append(name) }
                versions[record.itemID] = Version(
                    listing: .init(itemID: record.itemID, vector: version.vector, digest: version.digest), originID: version.originID,
                    writer: version.writerAdmission, name: credential?.name, group: credential?.groupName, permission: credential?.permission,
                    isClosed: isEligible && version.meaning == .cleanup, isValid: isEligible && content != nil)
            }
        }
        var coming: [(record: SyncMergeRecord, version: Version)] = []
        // The originals of open conflicts of which a side is Hidden. Without the original here, it may have been.
        var hidden = Set<SyncID>()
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
            if let origin = version.originID {
                openBranches.append(record.itemID)
                let original = versions[origin].flatMap { $0.isValid ? $0 : nil }
                if original == nil || original?.permission == .hidden || version.permission == .hidden { hidden.insert(origin) }
            }
            if version.hasContent { coming.append((record, version)) }
        }
        let ordered: [(record: SyncMergeRecord, version: Version)] =
            coming.filter { $0.version.originID == nil } + coming.filter { $0.version.originID != nil }
        for (record, version) in ordered {
            let isHidden = version.permission == .hidden || hidden.contains(version.originID ?? record.itemID)
            credentials.append(Credential(record: record, origin: version.originID, writer: version.writer, name: version.name ?? "",
                                          group: version.group, isHidden: isHidden))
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
