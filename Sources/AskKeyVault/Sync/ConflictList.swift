import AskKeyDevices
import Foundation
import GRDB

/// A person's choice for a conflict (credential-sync spec → Conflicts; Delete versus edit).
package enum SyncResolutionChoice: Equatable, Sendable {
    case keepThisMacs
    case keepTheOthers
    /// The other version is saved as a new item named `<name> (from <Mac>)`; this Mac's stays.
    case keepBoth
    /// Delete versus edit: a new item is created from the edit, and the original keeps the deletion.
    case keepTheEdit
    case acceptTheDeletion
}

/// An open conflict on a credential, as the person sees it.
package struct SyncConflict: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// Changed here and on another Mac.
        case edit
        /// Deleted on another Mac, changed here.
        case deletedThere
        /// Deleted here, changed on another Mac.
        case deletedHere
    }

    /// The original item.
    package let itemID: SyncID
    /// This Mac's credential of the original; a mapping kept after a deletion here names a row that is gone.
    package let credentialID: String?
    /// The `conflict` reason's source: the conflicting version's digest, or the branch's item ID.
    package let source: Data
    package let kind: Kind
    /// Shown here alone: this Mac's side is over the writer's cap or refused by a reader.
    package let isLocalOnly: Bool
    /// The Mac whose version meets this Mac's.
    package let otherWriter: DeviceID
    /// False until a build carries this Mac's unsent side onto a branch (or finds it local-only).
    package let isReady: Bool

    package var choices: [SyncResolutionChoice] {
        switch kind {
        case .edit: isLocalOnly ? [.keepThisMacs, .keepTheOthers] : [.keepThisMacs, .keepTheOthers, .keepBoth]
        case .deletedThere, .deletedHere: [.keepTheEdit, .acceptTheDeletion]
        }
    }
}

/// Both sides of one open conflict, from stored state.
struct SyncConflictSides: Equatable {
    let record: SyncItemRecord
    let source: Data
    let other: SyncStoredVersion
    let otherVersion: SyncItemVersion
    /// The other side's credential object; nil for a deletion.
    let theirs: BackupSnapshot.Credential?
    /// This Mac's side; nil for a deletion.
    let mine: BackupSnapshot.Credential?
    /// This Mac's side's vector; nil for an unknown update on no base.
    let mineVector: SyncVersionVector?
    /// The branch that carries one side.
    let branch: SyncID?
    /// The two digests a published resolution names; nil when no other Mac holds this Mac's side.
    let resolves: [SyncDigest]?
    let isLocalOnly: Bool
    let isReady: Bool

    var conflict: SyncConflict {
        let kind: SyncConflict.Kind = theirs == nil ? .deletedThere : mine == nil ? .deletedHere : .edit
        return SyncConflict(itemID: record.itemID, credentialID: record.credentialID, source: source, kind: kind,
                            isLocalOnly: isLocalOnly, otherWriter: otherVersion.writerDevice, isReady: isReady)
    }

    /// The pointwise maximum of both sides: a resolution's base, which its build raises by a fresh entry.
    func mergedVector() throws -> SyncVersionVector {
        try mineVector?.merged(with: otherVersion.vector) ?? otherVersion.vector
    }

    static func == (lhs: SyncConflictSides, rhs: SyncConflictSides) -> Bool {
        lhs.record.itemID == rhs.record.itemID && lhs.source == rhs.source && lhs.otherVersion == rhs.otherVersion
            && lhs.mine == rhs.mine && lhs.mineVector == rhs.mineVector && lhs.branch == rhs.branch
            && lhs.resolves == rhs.resolves && lhs.isLocalOnly == rhs.isLocalOnly && lhs.isReady == rhs.isReady
    }
}

extension SyncTables {
    /// Every open conflict on a credential item, by item and then source.
    func conflictSides() throws -> [SyncConflictSides] {
        var all: [SyncConflictSides] = []
        for record in try itemRecords(kind: .credential) {
            var sources: [Data] = try (record.payload.conflicts ?? []).map { try $0.version().digest.rawValue }
            for branch in try branchRecords(origin: record.itemID)
            where branch.payload.closed != true && branch.payload.createdHere != true {
                sources.append(branch.itemID.rawValue)
            }
            all += try sources.compactMap { try conflictSides(record, source: $0) }
        }
        return all
    }

    func conflictSides(itemID: SyncID, source: Data) throws -> SyncConflictSides? {
        guard let record = try itemRecord(itemID), record.kind == .credential else { return nil }
        return try conflictSides(record, source: source)
    }

    /// The sides of the conflict `source` names on the original `record`: an open branch that arrived, whose
    /// other side is this Mac's version of the original; or a conflicting version on the original, whose other
    /// side is this Mac's branch, its local-only revision, its unsent side (not ready until a build), or the
    /// version it applied.
    func conflictSides(_ record: SyncItemRecord, source: Data) throws -> SyncConflictSides? {
        let mine = try ownContent(record)
        if let branchID = SyncID(rawValue: source), let branch = try itemRecord(branchID), branch.kind == .branch,
           branch.payload.closed != true, branch.payload.createdHere != true, try branchOrigin(branch) == record.itemID,
           let stored = branch.payload.applied {
            let other = try stored.version()
            let own = try ownVersion(record)
            return SyncConflictSides(record: record, source: source, other: stored, otherVersion: other,
                                     theirs: try Self.credential(other), mine: mine, mineVector: own?.vector,
                                     branch: branchID, resolves: own.map { [$0.digest, other.digest] },
                                     isLocalOnly: false, isReady: own != nil)
        }
        guard let stored = try record.payload.conflicts?.first(where: { try $0.version().digest.rawValue == source })
        else { return nil }
        let other = try stored.version()
        let theirs = try Self.credential(other)
        func sides(_ vector: SyncVersionVector?, branch: SyncID? = nil, resolves: [SyncDigest]?, localOnly: Bool = false,
                   ready: Bool = true) -> SyncConflictSides {
            SyncConflictSides(record: record, source: source, other: stored, otherVersion: other, theirs: theirs,
                              mine: mine, mineVector: vector, branch: branch, resolves: resolves,
                              isLocalOnly: localOnly, isReady: ready)
        }
        if try hasOpenOwnBranch(record), let raw = record.payload.ownBranch, let branchID = SyncID(rawValue: raw),
           let own = try ownBranchVersion(record) {
            return sides(own.vector, branch: branchID, resolves: [other.digest, own.digest])
        }
        let reason = record.payload.permission?.reasons.first { $0.names(.conflict, source: source) }
        if let intent = try pendingIntent(record.itemID)?.value {
            return sides(try intent.base?.vector(), resolves: nil, localOnly: reason?.isLocalOnly == true,
                         ready: reason?.isLocalOnly == true)
        }
        guard try builtVersion(record.itemID) == nil, let applied = try record.payload.applied?.version() else {
            return sides(nil, resolves: nil, ready: false)
        }
        return sides(applied.vector, resolves: [other.digest, applied.digest])
    }

    /// A version's credential object; nil for a tombstone.
    private static func credential(_ version: SyncItemVersion) throws -> BackupSnapshot.Credential? {
        guard let content = try? SyncItemContent(version) else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        if case .credential(let credential) = content { return credential }
        return nil
    }
}

extension Vault {
    /// The open conflicts on credentials, for the person to decide.
    package func syncConflicts() throws -> [SyncConflict] {
        try store.readSyncTables { try $0.conflictSides().map(\.conflict) }
    }
}
