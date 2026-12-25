import AskKeyDevices
import Foundation
import GRDB

/// Discard (credential-sync spec → Holds: "publish this Mac's newest eligible version of the item, its waiting
/// send if any, with a covering vector; with none, a tombstone with a covering vector"). A collision's Discard
/// is the same choice and shares this one implementation (#462). The version is recorded as the item's intent
/// on the covering base, in the transaction that marks the held row decided; the build adds the fresh entry
/// after a complete fetch, as for every version.
extension VaultStore {
    /// Records `discard` for `record` on `base`. A version built here awaiting confirmation is part of the waiting send: it
    /// goes back to an intent, so the covering version replaces it and nothing waits on a send that can no longer be saved.
    /// A deletion also sets the deletion marker. Returns whether it is one.
    @discardableResult
    func publishDiscard(_ tables: SyncTables, record: inout SyncItemRecord, base: SyncVersionReference,
                        _ discard: SyncDiscard) throws -> Bool {
        _ = try tables.takeWaitingSend(record)
        var intent = discard.waiting ?? SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                                   credentialID: record.credentialID, action: .update)
        intent.base = base
        if intent.action == .create { intent.action = .update }
        if let object = discard.object {
            // A waiting edit goes out as it is. Any other content is the decision's, and a change of the permission or
            // recycle state stays the person's.
            if intent.revision == nil {
                intent.decision = SyncIntentDecision(held: base.digest,
                                                     permission: intent.choosesPermission == true ? intent.permission : nil,
                                                     recycledAt: intent.recycledAt)
                intent.revision = try SyncObjectCoding.encode(object)
                intent.permission = object.permission
                intent.recycledAt = object.deletedAt.map { sharedDateFormatter.string(from: $0) }
            }
        } else {
            if intent.action != .delete { intent.decision = SyncIntentDecision(held: base.digest) }
            intent.action = .delete
            (intent.revision, intent.permission, intent.recycledAt) = (nil, nil, nil)
            record.payload.deleted = true
            try tables.save(record)
        }
        try tables.saveIntent(intent)
        return discard.object == nil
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
