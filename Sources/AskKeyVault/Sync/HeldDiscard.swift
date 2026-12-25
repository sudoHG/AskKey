import AskKeyDevices
import Foundation
import GRDB

/// Discard (credential-sync spec → Holds: "publish this Mac's newest eligible version of the item, its waiting
/// send if any, with a covering vector; with none, a tombstone with a covering vector"). A collision's Discard
/// is the same choice and shares this one implementation (#462). The version is recorded as the item's intent
/// on the covering base, in the transaction that marks the held row decided; the build adds the fresh entry
/// after a complete fetch, as for every version.
extension VaultStore {
    /// Records the Discard of a held version of `record` on `base`: this Mac's waiting send if any, else `own`,
    /// its newest eligible content of the item (`syncDiscardContent`), else a tombstone, which also sets the
    /// deletion marker. A version built here awaiting confirmation is part of the waiting send: it goes back to
    /// an intent, so the covering version replaces it and nothing waits on a send that can no longer be saved. A
    /// waiting send that changed only the permission or recycle state carries `own` as its content, never a held
    /// version's: the eligible content as it stands, with the permission the person chose. Over a held version (with
    /// `fallbackRecycle`, the row returns to its fallback) that choice only makes the content's stricter (Fable
    /// R1-1); over eligible content it stands as chosen (Fable R1-2). Its recycle state is the waiting change's, or,
    /// with `fallbackRecycle`, the fallback's unless only the change recycles it, as `writeFallbackRow` writes the
    /// row (Astra R1-4). An outstanding Hide is published either way. Returns whether it records a tombstone.
    @discardableResult
    func publishDiscard(_ tables: SyncTables, record: inout SyncItemRecord, base: SyncVersionReference,
                        own: BackupSnapshot.Credential?, fallbackRecycle: Bool = false) throws -> Bool {
        let state = record.payload.permission
        let decided = base.digest
        if var intent = try tables.takeWaitingSend(record) {
            // Whether the change was made over a held version, read before the covering base replaces its own.
            let overHeld = try fallbackRecycle || tables.isBasedOnHeld(intent)
            intent.base = base
            if intent.action == .create { intent.action = .update }
            if intent.action != .delete, intent.revision == nil {
                // The waiting change is out of the queue, so this is the eligible content without its overlay.
                if own != nil, var object = try tables.ownCredentialObject(record) ?? own {
                    // The eligible content's permission with the person's choice, and one recycle state for the row
                    // and the version (Astra R1-4).
                    let chosen = intent.choosesPermission == true ? intent.permission : nil
                    let recycle = intent.recycledAt
                    if let chosen { object.permission = overHeld ? .strictest(object.permission, [chosen]) : chosen }
                    object.permission = state?.publishing(object.permission) ?? object.permission
                    let recycled = try SyncTables.recycleTime(recycle)
                    object.deletedAt = fallbackRecycle ? object.deletedAt ?? recycled : recycled
                    intent.permission = object.permission
                    intent.recycledAt = object.deletedAt.map { sharedDateFormatter.string(from: $0) }
                    intent.revision = try SyncObjectCoding.encode(object)
                    // The content is the decision's; the change of the permission or recycle state stays the person's.
                    intent.decision = SyncIntentDecision(held: decided, permission: chosen, recycledAt: recycle)
                } else {
                    intent.action = .delete
                    intent.decision = SyncIntentDecision(held: decided)
                }
            }
            if intent.action == .delete {
                intent.revision = nil
                intent.permission = nil
                intent.recycledAt = nil
                record.payload.deleted = true
                try tables.save(record)
            }
            try tables.saveIntent(intent)
            return intent.action == .delete
        }
        if var object = own {
            object.permission = state?.publishing(object.permission) ?? object.permission
            try tables.saveIntent(SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                             credentialID: record.credentialID, base: base, action: .update,
                                             revision: try SyncObjectCoding.encode(object), permission: object.permission,
                                             recycledAt: object.deletedAt.map { sharedDateFormatter.string(from: $0) },
                                             decision: SyncIntentDecision(held: decided)))
            return false
        }
        record.payload.deleted = true
        try tables.save(record)
        try tables.saveIntent(SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                         credentialID: record.credentialID, base: base, action: .delete,
                                         decision: SyncIntentDecision(held: decided)))
        return true
    }

    /// The content Discard publishes when no waiting change carries its own: this Mac's newest eligible content
    /// of the item, never a held version's (`eligibleOwnVersion`); or, for a credential bound here with no known
    /// version, its row's content, since unknown is never absent (Fable R1-6). Nil for a pending deletion, when
    /// this Mac has no eligible version, or when its copy is gone (deleted for good, or restored as a new item),
    /// since content published then would bring back an item this Mac no longer has: a tombstone (Astra R1-10).
    func syncDiscardContent(_ tables: SyncTables, _ record: SyncItemRecord) throws -> BackupSnapshot.Credential? {
        guard let id = record.credentialID, try CredentialRecord.exists(tables.db, key: id) else { return nil }
        if let own = try tables.ownContent(record) { return own }
        if try tables.pendingIntent(record.itemID)?.value.action == .delete { return nil }
        guard record.kind == .credential, record.payload.deleted != true,
              try tables.ownVersion(record) == nil, try tables.builtVersion(record.itemID) == nil,
              let row = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) else { return nil }
        return try row.snapshotCredential(key: try requireCredentialAuthenticationKey(), validating: false)
    }

    /// Moves the credential to the Recycle Bin with its local clock, as an applied tombstone does; a credential
    /// already in the bin keeps its time and clock. Returns whether its row changed.
    func recycleForDiscard(_ tables: SyncTables, credentialID id: String, now: Date) throws -> Bool {
        guard let current = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential),
              current.deletedAt == nil else { return false }
        var row = current
        row.deletedAt = sharedDateFormatter.string(from: now)
        try recycleClock(tables, &row, previous: current, now: now)
        try credentialForPersistence(row).update(tables.db)
        return true
    }
}

extension SyncTables {
    /// Whether the intent's change was made on a version held from an ended admission. Defence in depth: Discard
    /// decides such a change through `fallbackRecycle` on every path tested here; this also covers a change the
    /// covering move did not reach (a T9c follow-up).
    func isBasedOnHeld(_ intent: SyncIntent) throws -> Bool {
        guard let raw = intent.base?.digest, let digest = SyncDigest(rawValue: raw) else { return false }
        return try heldReason(itemID: try intent.item, digest: digest) == .endedAdmission
    }

    /// This Mac's unsent change of a credential item as one intent, taken out of the queue (`waitingSend`).
    func takeWaitingSend(_ record: SyncItemRecord) throws -> SyncIntent? {
        let intent = try waitingSend(record)
        if let built = try builtVersion(record.itemID) { try deleteOutbound(sequence: built.sequence) }
        if let pending = try pendingIntent(record.itemID) { try deleteOutbound(sequence: pending.sequence) }
        return intent
    }

    /// This Mac's unsent change of a credential item as one intent: its pending intent, with the content of a
    /// version it built made explicit, or, with no pending intent, that built version back as an intent on its
    /// own vector. A restriction-only version comes back as the change of permission or recycle state it is, with
    /// no revision, so a Keep folds it in (Fable R1-2). Nil when it has neither.
    func waitingSend(_ record: SyncItemRecord) throws -> SyncIntent? {
        var intent = try pendingIntent(record.itemID)?.value
        guard let built = try builtVersion(record.itemID) else { return intent }
        let version = try built.value.version(), object = Self.credentialContent(of: version)
        let revisionless = built.value.isRevisionless
        if intent == nil {
            intent = try self.intent(publishing: version, built: built.value, of: record)
        } else if revisionless, intent?.action != .delete, intent?.revision == nil, intent?.resolves == nil,
                  intent?.choosesPermission != true, built.value.choosesPermission == true, let object {
            // A permission chosen in the built change stays the person's under a later recycle (Fable R1-8). A
            // later edit or resolution carries the newer permission itself, which stays (Astra R1-1 = Fable R1-3).
            intent?.choosesPermission = true
            intent?.permission = object.permission
        } else if !revisionless, intent?.action != .delete, intent?.revision == nil, let object {
            intent?.revision = try SyncObjectCoding.encode(object)
            // A decision's built content stays the decision's under a later change of the person's (Fable R1-4).
            if let decision = built.value.decision, intent?.decision == nil {
                let chosen = intent?.choosesPermission == true ? intent?.permission : nil
                let recycle = intent?.recycledAt
                intent?.decision = SyncIntentDecision(held: decision.held, permission: chosen ?? decision.permission,
                                                      recycledAt: recycle)
            }
        }
        return intent
    }

    /// A version of this Mac's as the intent that publishes it once more: the one `built` here, or without it the applied
    /// one, whose content the build takes from there.
    private func intent(publishing version: SyncItemVersion, built: SyncBuiltVersion?, of record: SyncItemRecord) throws -> SyncIntent {
        let object = Self.credentialContent(of: version)
        let content = built?.isRevisionless == false ? try object.map(SyncObjectCoding.encode) : nil
        return SyncIntent(
            itemID: record.itemID.rawValue, kind: record.kind.rawValue, credentialID: record.credentialID,
            base: SyncVersionReference(version), action: version.contentFormat == SyncItemVersion.tombstoneFormat ? .delete : .update,
            revision: record.kind == .group ? version.content : content, permission: object?.permission,
            recycledAt: object?.deletedAt.map { sharedDateFormatter.string(from: $0) },
            resolves: version.resolves.isEmpty ? nil : version.resolves.map(\.rawValue), decision: built?.decision,
            choosesPermission: built?.choosesPermission)
    }

    private static func credentialContent(of version: SyncItemVersion) -> BackupSnapshot.Credential? {
        if case .credential(let credential)? = try? SyncItemContent(version) { credential } else { nil }
    }

    /// Queues again, unchanged, each version that this Mac wrote under `admission` and an epoch above `epoch`, the fork's,
    /// and that is still its newest of the item (credential-sync spec → Freeze and branch choice → Choosing). A change
    /// that is pending on the item is written under the branch chosen anyway, and is only marked, so that it also is if the
    /// person takes it back. So is what follows from an open decision. A version still unconfirmed stays until the build
    /// replaces it.
    func queueVersionsAgain(by admission: SyncDigest, above epoch: UInt32) throws {
        for record in try readableRecords(kind: .credential) + readableRecords(kind: .group) {
            _ = try ifReadable {
                guard let version = try ownVersion(record), version.writerAdmission == admission, version.firstEpoch > epoch,
                      var intent = try pendingIntent(record.itemID)?.value ?? republication(of: version, record) else { return }
                intent.republishes = true
                try saveIntent(intent)
            }
        }
    }

    private func republication(of version: SyncItemVersion, _ record: SyncItemRecord) throws -> SyncIntent? {
        guard try !hasOpenDecision(record) else { return nil }
        var intent = try intent(publishing: version, built: builtVersion(record.itemID)?.value, of: record)
        // An outstanding Hide is published whatever the version said.
        intent.permission = intent.permission.map { record.payload.permission?.publishing($0) ?? $0 }
        return intent
    }

    /// Whether this Mac's waiting send changes content: a revision or deletion, pending or built. A waiting change
    /// of only the permission or recycle state carries the content Discard publishes instead.
    func hasWaitingContent(_ record: SyncItemRecord) throws -> Bool {
        guard let intent = try waitingSend(record), intent.decision == nil else { return false }
        return intent.revision != nil || intent.action == .delete
    }

    /// Whether a waiting change of content would build: a deletion does, and a revision a reader takes within the
    /// writer's cap. One that would not is never turned into a branch (Astra R1-11, Fable R1-8).
    func waitingChangeBuilds(_ record: SyncItemRecord) throws -> Bool {
        guard let intent = try waitingSend(record), intent.decision == nil, intent.revision != nil,
              intent.action != .delete else { return true }
        guard let content = try encodedContent(intent, record: record) else { return false }
        let base = try intent.base?.vector()
        return Self.isValidContent(content)
            && SyncWriterCap.fits(vectorCount: (base?.entries.count ?? 0) + 1, contentCount: content.count)
    }
}

private extension SyncBuiltVersion {
    /// A version built from a change of only the permission or recycle state is that change again (Astra R2-1).
    var isRevisionless: Bool { restrictionOnly || withoutRevision == true }
}
