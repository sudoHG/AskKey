import AskKeyDevices
import CryptoKit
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
    /// What the credential is called: here, or else on the other side.
    package let name: String?
    /// The Mac whose version meets this Mac's.
    package let otherWriter: DeviceID
    /// What that Mac is called; nil if this Mac never read it.
    package let macName: String?
    /// Until a build carries this Mac's unsent side onto a branch (or finds it local-only), while an earlier resolution of
    /// the same original is unsent, while a name collision of the original is open, which is decided first, for an arrived
    /// branch while a conflict on the original is open, which is decided first too, and for a branch Keep released until
    /// its republished version is confirmed. Without a library nothing is built or confirmed, so none of these waits for
    /// that. Nil when the conflict can be decided.
    package let waitsFor: SyncDecisionWait?
    package var isReady: Bool { waitsFor == nil }
    /// False for a side that no other Mac can hold: one shown here alone, or an unsent one without a library.
    package let offersKeepBoth: Bool
    /// What the person decides on: both displayed sides and this Mac's unsent change, if any. A choice passes it
    /// back, and is refused if it changed (Astra R1-7).
    package let token: Data

    package var choices: [SyncResolutionChoice] {
        switch kind {
        case .edit: offersKeepBoth ? [.keepThisMacs, .keepTheOthers, .keepBoth] : [.keepThisMacs, .keepTheOthers]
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
    var isReady: Bool
    var waitsFor: SyncDecisionWait?
    var offersKeepBoth = true
    var token = Data()
    var name: String?
    var macName: String?

    /// This Mac's side is a deletion: a pending one, or its own version a tombstone. Nil derives it from `mine`.
    var mineDeleted: Bool?

    var conflict: SyncConflict {
        let deletedHere: Bool = mineDeleted ?? (mine == nil)
        let kind: SyncConflict.Kind = theirs == nil ? .deletedThere : deletedHere ? .deletedHere : .edit
        return SyncConflict(itemID: record.itemID, credentialID: record.credentialID, source: source, kind: kind,
                            isLocalOnly: isLocalOnly, name: name, otherWriter: otherVersion.writerDevice, macName: macName,
                            waitsFor: waitsFor, offersKeepBoth: offersKeepBoth, token: token)
    }

    /// The pointwise maximum of both sides: a resolution's base, which its build raises by a fresh entry.
    func mergedVector() throws -> SyncVersionVector {
        try mineVector?.merged(with: otherVersion.vector) ?? otherVersion.vector
    }

    static func == (lhs: SyncConflictSides, rhs: SyncConflictSides) -> Bool {
        lhs.record.itemID == rhs.record.itemID && lhs.source == rhs.source && lhs.otherVersion == rhs.otherVersion
            && lhs.mine == rhs.mine && lhs.mineVector == rhs.mineVector && lhs.branch == rhs.branch
            && lhs.resolves == rhs.resolves && lhs.isLocalOnly == rhs.isLocalOnly && lhs.isReady == rhs.isReady
            && lhs.token == rhs.token
    }
}

extension SyncTables {
    /// Every open conflict on a credential item, by item and then source. A credential's own row that does not open may
    /// hold one, so it counts as missing. A branch counts, whether its own row or the one of what was built for it does not
    /// open, only while the credential's `conflict` reason names it: that one is open.
    func conflictSides() throws -> SyncDecisionList<SyncConflictSides> {
        let records = try scannedRecords(kind: .credential), stored = try scannedRecords(kind: .branch)
        var branches: [SyncID: [SyncID]] = [:]
        var lost = Set(stored.refused.compactMap { $0.itemID?.rawValue })
        for branch in stored.readable
        where branch.payload.closed != true && branch.payload.withdrawn != true && branch.payload.createdHere != true {
            guard let origin = try ifReadable({ try branchOrigin(branch) }) else {
                lost.insert(branch.itemID.rawValue)
                continue
            }
            if let origin { branches[origin, default: []].append(branch.itemID) }
        }
        var all = SyncDecisionList<SyncConflictSides>(missingCount: records.refused.count)
        for record in records.readable {
            var sources: [Data] = try (record.payload.conflicts ?? []).map { try $0.version().digest.rawValue }
            sources += (branches[record.itemID] ?? []).map(\.rawValue)
            for source in sources { try all.add(self) { try conflictSides(record, source: source) } }
            let reasons = (record.payload.permission?.reasons ?? []).filter { $0.kind == .conflict }
            for reason in reasons where lost.contains(reason.source) { all.addMissing() }
        }
        return all
    }

    func conflictSides(itemID: SyncID, source: Data) throws -> SyncConflictSides? {
        guard let record = try itemRecord(itemID), record.kind == .credential else { return nil }
        return try conflictSides(record, source: source)
    }

    /// The sides with their decision token and final readiness.
    func conflictSides(_ record: SyncItemRecord, source: Data) throws -> SyncConflictSides? {
        guard var sides = try bareSides(record, source: source) else { return nil }
        let pending = try pendingIntent(record.itemID)?.value
        if sides.mine == nil {
            let tombstone: Bool = try ownVersion(record)?.contentFormat == SyncItemVersion.tombstoneFormat
            sides.mineDeleted = pending.map { $0.action == .delete } ?? tombstone
        }
        let alone = try !isBound()
        if pending?.resolves != nil, !alone { sides.isReady = false }
        // A collision's choice would replace the resolution this one records, so the collision is decided first (#467
        // Astra R2-1).
        if try (sides.resolves != nil || alone && !sides.isLocalOnly) && !collisions(on: record.itemID).isEmpty {
            sides.isReady = false
        }
        let isBehindConflict: Bool = sides.branch != nil && sides.resolves != nil
            && record.payload.ownBranch != sides.branch?.rawValue && !(record.payload.conflicts ?? []).isEmpty
        if isBehindConflict { sides.isReady = false }
        // The version that stands here says what this Mac's side is, so nothing shows or decides the sides before it.
        if try withdrawalWait(on: record) != nil { sides.isReady = false }
        if !sides.isReady { sides.waitsFor = try decisionWait(on: record, besidesConflict: isBehindConflict) }
        sides.offersKeepBoth = !sides.isLocalOnly && (sides.resolves != nil || !alone)
        var hasher = SHA256()
        hasher.update(data: sides.otherVersion.digest.rawValue)
        hasher.update(data: try ownVersion(record)?.digest.rawValue ?? Data(count: SyncDigest.byteCount))
        hasher.update(data: record.payload.permission?.shownMark ?? Data())
        if let pending { hasher.update(data: try SyncOutboundPayload(intent: pending).encoded()) }
        // Without a library an edit changes the credential's row alone.
        if alone, let id = record.credentialID,
           let tag = try CredentialRecord.filter(key: id).select(Column("authentication_tag"), as: Data.self).fetchOne(db) {
            hasher.update(data: tag)
        }
        sides.token = Data(hasher.finalize())
        return sides
    }

    /// The sides of the conflict `source` names on the original `record`: an open branch that arrived, whose
    /// other side is this Mac's version of the original; or a conflicting version on the original, whose other
    /// side is this Mac's branch, its local-only revision, its unsent side (not ready until a build), or the
    /// version it applied.
    private func bareSides(_ record: SyncItemRecord, source: Data) throws -> SyncConflictSides? {
        let mine = try ownContent(record)
        // Without a library nothing is built, sent or confirmed any more, so no decision waits for that (`isBound`).
        let alone = try !isBound()
        if let branchID = SyncID(rawValue: source), let branch = try itemRecord(branchID), branch.kind == .branch,
           branch.payload.closed != true, branch.payload.withdrawn != true, branch.payload.createdHere != true,
           try branchOrigin(branch) == record.itemID,
           let stored = try branch.payload.applied ?? keptBranchVersion(branchID) {
            let other = try stored.version()
            let own = try branchCounterpart(of: record)
            // A withdrawn version is not this Mac's side until its hold is decided ("held first"), and a branch
            // Keep released not until its republished version is confirmed (`SyncRecordPayload.republishing`).
            let ready: Bool = try (alone || branch.payload.republishing != true) && own != nil
                && ownVersion(record).map { try !isUndecidedHeld($0) } ?? true
            // A pending covering version's base joins this Mac's side, so a resolution covers it too (Astra R2-3).
            var mineVector = try own?.vector()
            if let base = try pendingIntent(record.itemID)?.value.base?.vector() {
                mineVector = try mineVector.map { try $0.merged(with: base) }
            }
            return SyncConflictSides(record: record, source: source, other: stored, otherVersion: other,
                                     theirs: try Self.credential(other), mine: mine, mineVector: mineVector,
                                     branch: branchID,
                                     resolves: own.flatMap { SyncDigest(rawValue: $0.digest) }.map { [$0, other.digest] },
                                     isLocalOnly: false, isReady: ready)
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
            var vector = own.vector
            if let base = try pendingIntent(record.itemID)?.value.base?.vector() { vector = try vector.merged(with: base) }
            return sides(vector, branch: branchID, resolves: [other.digest, own.digest])
        }
        let reason = record.payload.permission?.reasons.first { $0.names(.conflict, source: source) }
        // An unsent side is decided as a local-only one then, once nothing held on the item comes before it.
        let settlesAlone = try alone && undecidedHeld(on: record.itemID).isEmpty
        if let intent = try pendingIntent(record.itemID)?.value {
            return sides(try intent.base?.vector(), resolves: nil, localOnly: reason?.isLocalOnly == true,
                         ready: reason?.isLocalOnly == true || settlesAlone)
        }
        let built = try builtVersion(record.itemID)?.value.version()
        guard built == nil, let applied = try record.payload.applied?.version() else {
            return sides(alone ? built?.vector : nil, resolves: nil, ready: settlesAlone)
        }
        return sides(applied.vector, resolves: [other.digest, applied.digest])
    }

    /// The branch a Keep turned this Mac's waiting change into, built here and awaiting confirmation: it is shown
    /// as the other side, as a branch that arrived is (`HeldBuild.swift`).
    private func keptBranchVersion(_ branchID: SyncID) throws -> SyncStoredVersion? {
        guard let built = try builtVersion(branchID)?.value else { return nil }
        return SyncStoredVersion(SyncInboundItem(version: try built.version(), wrapEpoch: built.epoch))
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
    package func syncConflicts() throws -> SyncDecisionList<SyncConflict> {
        let store = try store
        return try store.readSyncTables { tables in
            let open = try tables.conflictSides(), macs = try tables.memberList()
            return SyncDecisionList(try open.map { sides in
                var sides = sides
                sides.name = try sides.mine?.name ?? sides.theirs?.name ?? store.syncName(tables, sides.record)
                sides.macName = macs.name(of: sides.otherVersion.writerAdmission)
                return sides.conflict
            }, missingCount: open.missingCount)
        }
    }
}
