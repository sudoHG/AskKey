import AskKeyDevices
import Foundation
import GRDB

/// What Discard publishes for a credential item, from the stored rows alone, so that a read shows the person exactly
/// this before they choose (`DecisionSides.swift`).
struct SyncDiscard: Equatable {
    /// This Mac's side as the covering version carries it; nil for a deletion.
    let object: BackupSnapshot.Credential?
    /// The waiting send that the covering version takes over, with what an earlier decision wrote into it given up.
    let waiting: SyncIntent?
}

extension VaultStore {
    /// This Mac's side of the held version `held` of `record`, or of a branch of it: what Discard publishes, in each of its
    /// three ways, and nil for a deletion. A held branch, and a hold that took the other side of this Mac's own branch, are
    /// resolved as Keep This Mac's.
    func syncDiscardSide(_ tables: SyncTables, of held: SyncItemVersion, on record: SyncItemRecord,
                         allowRemote: Bool) throws -> BackupSnapshot.Credential? {
        if try held.kind == .branch || tables.isOrphanedOwnBranch(record) {
            return try tables.ownContent(record)?.keptHere(record.payload.permission, allowRemote: allowRemote)
        }
        return try syncDiscard(tables, of: held, on: record).object
    }

    /// Discard of `held`, a held version of the item or a name collision: this Mac's waiting send if any, else its newest
    /// eligible content of the item (`settledContent`), else a deletion. A waiting send that changed only the permission or
    /// recycle state carries the eligible content, never a held version's, with the permission the person chose. Over a
    /// held version that choice only makes the content's stricter (Fable R1-1); over eligible content it stands as chosen
    /// (Fable R1-2). Its recycle state is the waiting change's, or, where the row returns to its fallback, the fallback's
    /// unless only the change recycles it, as `writeFallbackRow` writes the row (Astra R1-4). An outstanding Hide is
    /// published either way.
    func syncDiscard(_ tables: SyncTables, of held: SyncItemVersion, on record: SyncItemRecord) throws -> SyncDiscard {
        let isWithdrawn: Bool = try record.payload.applied?.version().digest == held.digest
        var waiting = try tables.waitingSend(record)
        if isWithdrawn, let send = waiting { waiting = try tables.yieldingDecidedContent(send, of: record) }
        if let waiting, waiting.action == .delete { return SyncDiscard(object: nil, waiting: waiting) }
        if let waiting, waiting.revision != nil {
            let content = try tables.encodedContent(waiting, record: record).map(SyncObjectCoding.storedCredential)
            return SyncDiscard(object: content?.taken(record.payload.permission), waiting: waiting)
        }
        guard var object = try settledContent(tables, record) else { return SyncDiscard(object: nil, waiting: waiting) }
        if let waiting {
            if waiting.choosesPermission == true, let chosen = waiting.permission {
                let overHeld = try isWithdrawn || tables.isBasedOnHeld(waiting)
                object.permission = overHeld ? .strictest(object.permission, [chosen]) : chosen
            }
            let recycled = try SyncTables.recycleTime(waiting.recycledAt)
            object.deletedAt = isWithdrawn ? object.deletedAt ?? recycled : recycled
        }
        return SyncDiscard(object: object.taken(record.payload.permission), waiting: waiting)
    }

    /// This Mac's newest eligible content of the item, without what waits to be sent, and never a held version's; or, for a
    /// credential bound here with no known version, its row's, since unknown is never absent (Fable R1-6). Nil when this Mac
    /// has no eligible version, or when its copy is gone (deleted for good, or restored as a new item), since content
    /// published then would bring back an item this Mac no longer has (Astra R1-10).
    private func settledContent(_ tables: SyncTables, _ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        guard let id = record.credentialID, try CredentialRecord.exists(tables.db, key: id) else { return nil }
        guard let known = try tables.ownBranchVersion(record) ?? record.payload.applied?.version()
                ?? tables.builtVersion(record.itemID)?.value.version() else { return try syncRowContent(tables, record) }
        let eligible = try tables.isHeldFromEndedAdmission(known) ? tables.eligibleFallback(record)?.version() : known
        guard let eligible, eligible.contentFormat == SyncItemVersion.contentFormat, eligible.kind != .group else { return nil }
        return try SyncObjectCoding.storedCredential(eligible.content)
    }

    /// The content of the credential's row, for one bound here with no known version that was not deleted.
    func syncRowContent(_ tables: SyncTables, _ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        guard record.kind == .credential, record.payload.deleted != true, let id = record.credentialID,
              let row = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) else { return nil }
        return try row.snapshotCredential(key: try requireCredentialAuthenticationKey(), validating: false)
    }
}

extension BackupSnapshot.Credential {
    /// This Mac's side as a choice for it publishes it (Local content edit; Keep This Mac's).
    func keptHere(_ state: SyncPermissionState?, allowRemote: Bool) -> Self {
        var object = self
        object.permission = state?.publishingOwn(permission, allowRemote: allowRemote) ?? permission
        return object
    }

    /// Any other side as a choice for it publishes it: Hidden while a Hide of the person's is outstanding.
    func taken(_ state: SyncPermissionState?) -> Self {
        var object = self
        object.permission = state?.publishing(permission) ?? permission
        return object
    }

    /// The held content as Keep publishes it, with what it folds in of a waiting change: a permission the person chose only
    /// makes it stricter (Fable R1-1).
    func keptHeld(folding change: SyncIntentDecision?, _ state: SyncPermissionState?) throws -> Self {
        var object = taken(state)
        object.permission = .strictest(object.permission, [change?.permission].compactMap { $0 })
        if let recycledAt = change?.recycledAt { object.deletedAt = try SyncTables.recycleTime(recycledAt) }
        return object
    }
}

extension SyncTables {
    /// Before Discard of a withdrawn version: an earlier decision's content not confirmed yet, other than a Keep's, gives
    /// way, as it does to a Keep (Astra R1-1), and only the person's change of the permission or recycle state in it stays.
    /// That content was this Mac's eligible content when decided, which the departure may since have withdrawn; the row
    /// returns to the fallback, and the covering version publishes the same (R4 Fable R2-1).
    fileprivate func yieldingDecidedContent(_ waiting: SyncIntent, of record: SyncItemRecord) throws -> SyncIntent {
        guard let decision = waiting.decision, try !waitsWithKeptContent(record) else { return waiting }
        return SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                          credentialID: record.credentialID, base: waiting.base, action: .update,
                          permission: decision.permission, recycledAt: decision.recycledAt,
                          choosesPermission: decision.permission == nil ? nil : true)
    }

    /// What a Keep folds into the version it publishes, instead of turning the waiting change into a branch: an earlier
    /// decision's content gives way to this one, whose base covers it, and only the person's change in it stays (Fable
    /// N-2); a change of only the permission or recycle state is that change. Nil for a local edit or deletion.
    func foldedChange(_ waiting: SyncIntent, keeping held: SyncDigest) -> SyncIntentDecision? {
        if let decision = waiting.decision { return decision }
        guard waiting.revision == nil, waiting.action != .delete else { return nil }
        return SyncIntentDecision(held: held.rawValue, permission: waiting.choosesPermission == true ? waiting.permission : nil,
                                  recycledAt: waiting.recycledAt)
    }
}
