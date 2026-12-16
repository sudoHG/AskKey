import AskKeyDevices
import Foundation

/// This Mac's newest version of a record, sent or not (credential-sync spec → Items → Versions, Unsent
/// changes): what an arriving version is compared with, what a new intent builds on, and what a
/// recompute of the row's recycle state and expiry starts from.
enum SyncOwnVersion {
    /// A pending intent, which has no counter: it counts as its base vector plus an entry for this Mac
    /// above every counter. A credential bound here with no known version counts the same with no
    /// base, unknown rather than absent, so no arrival replaces it unseen.
    case pending(base: SyncVersionVector?)
    /// The newer of the version built here awaiting confirmation and the applied version.
    case version(SyncItemVersion)
    /// No version here.
    case none

    /// Applied if the arrival dominates; ignored if it is dominated, or equal with the same digest; a
    /// conflict otherwise. Nothing dominates a pending intent. Without this Mac's device ID, an arrival
    /// above the base anywhere is a conflict.
    func arrival(_ version: SyncItemVersion, ownDevice: DeviceID?) -> SyncArrival {
        switch self {
        case .none: return .apply
        case .version(let newest):
            return SyncVersionVector.arrival(version.vector, digest: version.digest, against: newest.vector,
                                             digest: newest.digest)
        case .pending(let base):
            let dominated = version.vector.entries.allSatisfy {
                $0.device == ownDevice || $0.counter <= (base?.counter(for: $0.device) ?? 0)
            }
            return dominated ? .ignore : .conflict
        }
    }
}

extension SyncTables {
    /// This Mac's newest version of `record`: its pending intent, else the newer of its built and
    /// applied versions, else, for a credential bound here, unknown.
    func ownNewest(_ record: SyncItemRecord) throws -> SyncOwnVersion {
        if let intent = try pendingIntent(record.itemID)?.value {
            return .pending(base: try intent.base?.vector())
        }
        if let version = try ownVersion(record) { return .version(version) }
        if record.kind == .credential, record.credentialID != nil { return .pending(base: nil) }
        return .none
    }

    /// The newer of the item's version built here awaiting confirmation and its applied version: what a
    /// new intent's base is. While this Mac's side of a conflict on the original lives on a branch it built,
    /// that branch's newest version stands for it (credential-sync spec → Conflicts).
    func ownVersion(_ record: SyncItemRecord) throws -> SyncItemVersion? {
        if let branch = try ownBranchVersion(record) { return branch }
        return try newestOwn(record.itemID, applied: record.payload.applied)
    }

    /// The newest version of the branch this Mac built for its side of the conflict open on `record`.
    func ownBranchVersion(_ record: SyncItemRecord) throws -> SyncItemVersion? {
        guard let raw = record.payload.ownBranch else { return nil }
        guard let id = SyncID(rawValue: raw) else { throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue) }
        return try newestOwn(id, applied: try itemRecord(id)?.payload.applied)
    }

    /// The newer of an item's built version awaiting confirmation and its applied version.
    func newestOwn(_ itemID: SyncID, applied stored: SyncStoredVersion?) throws -> SyncItemVersion? {
        let applied = try stored?.version()
        guard let built = try builtVersion(itemID)?.value.version() else { return applied }
        guard let applied, applied.vector.compare(built.vector) == .dominates else { return built }
        return applied
    }

    /// This Mac's own content for a credential item, a deletion as nil: what a pending intent publishes, as a
    /// build would take it (its revision or base content, with its permission and recycle state), else its newest
    /// version's content (Fable R1-2, Astra R1-9).
    func ownContent(_ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        if let intent = try pendingIntent(record.itemID)?.value {
            guard intent.action != .delete, let encoded = try encodedContent(intent, record: record) else { return nil }
            return try SyncObjectCoding.storedCredential(encoded)
        }
        return try ownCredentialObject(record)
    }

    /// The credential object of this Mac's own content for the item: its pending revision, else its
    /// newest version's. Nil for a tombstone or when it has none.
    func ownCredentialObject(_ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        if let revision = try pendingIntent(record.itemID)?.value.revision {
            return try SyncObjectCoding.storedCredential(revision)
        }
        // Only Keep re-signs withdrawn content: a held version is never this Mac's content (`HeldModel.swift`).
        guard let version = try eligibleOwnVersion(record), version.contentFormat == SyncItemVersion.contentFormat,
              version.kind != .group else { return nil }
        return try SyncObjectCoding.storedCredential(version.content)
    }

    /// The row limits this Mac's own version of the credential imposes: an intent's recycle state and
    /// its revision's expiry, else its base's; or those of a version built here. Nil when this Mac has
    /// neither, so the applied version decides.
    func ownLimits(_ record: SyncItemRecord) throws -> SyncRowLimits? {
        if let intent = try pendingIntent(record.itemID)?.value {
            guard intent.action != .delete else { return nil }
            let expiry = try ownCredentialObject(record)?.expiresAt
            return SyncRowLimits(deletedAt: intent.recycledAt, expiresAt: expiry.map { sharedDateFormatter.string(from: $0) })
        }
        // A version this Mac built: awaiting confirmation, or the branch carrying its side of a conflict.
        var own = try ownBranchVersion(record)
        if own == nil, let built = try builtVersion(record.itemID)?.value.version(),
           try ownVersion(record)?.digest == built.digest {
            own = built
        }
        guard let own, case .credential(let credential)? = try? SyncItemContent(own) else { return nil }
        return SyncRowLimits(deletedAt: credential.deletedAt.map { sharedDateFormatter.string(from: $0) },
                             expiresAt: credential.expiresAt.map { sharedDateFormatter.string(from: $0) })
    }

    /// The group object of this Mac's own newest version of a group item: its pending revision, else
    /// its newest version's.
    func ownGroup(_ record: SyncItemRecord) throws -> (name: String, present: Bool)? {
        if let revision = try pendingIntent(record.itemID)?.value.revision { return try SyncObjectCoding.group(revision) }
        guard let version = try eligibleOwnVersion(record), version.kind == .group,
              version.contentFormat == SyncItemVersion.contentFormat else { return nil }
        return try SyncObjectCoding.group(version.content)
    }

    /// The names a group item gives the stored group list: this Mac's own newest version of it while
    /// present, and each open conflicting version's while present. A group created here names its group
    /// from the change on, before it is sent.
    func groupNames(_ record: SyncItemRecord) throws -> [String] {
        guard record.kind == .group else { return [] }
        let own = try ownGroup(record).flatMap { $0.present ? $0.name : nil }
        let conflicting = try (record.payload.conflicts ?? []).compactMap { stored -> String? in
            guard case .group(let name, let present)? = try? SyncItemContent(try stored.version()) else {
                throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
            }
            return present ? name : nil
        }
        return [own].compactMap { $0 } + conflicting
    }
}
