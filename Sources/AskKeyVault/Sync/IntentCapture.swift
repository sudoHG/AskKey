import AskKeyDevices
import Foundation
import GRDB

/// Outbound capture (credential-sync spec → Sending → Local changes). On a member, every Vault change
/// path updates the item's intent in the transaction that writes the change: creation, the writes
/// that `applyLocalSyncChange` rules, Recycle Bin restore, permanent delete and both purges, groups,
/// the agent commits and backup import. The sync apply path captures nothing, so nothing sync writes
/// echoes back. A Mac that never founded or joined a library has no binding and records nothing.
extension VaultStore {
    /// The sync tables when this transaction records intents: the library is at 0004 and this Mac is in
    /// a library.
    func syncCaptureTables(_ db: Database) throws -> SyncTables? {
        guard let tables = try syncTables(in: db), try tables.isBound() else { return nil }
        return tables
    }

    /// A credential created here (the App, an agent write, a backup import), in its insert's
    /// transaction and before the row is written: it is bound to a new item as a local create, with the
    /// permission table's state for its permission, and its create intent publishes its whole content
    /// and recycle state. While the Mac is frozen, as the other bound rows' `freeze` reasons show, the
    /// new binding takes the reason too, and `row` takes the effective permission.
    func captureSyncCreation(_ db: Database, _ row: inout CredentialRecord, capture: SyncCapture) throws {
        guard let tables = try syncCaptureTables(db) else { return }
        guard let own = CredentialPermission(rawValue: row.permission) else {
            throw VaultError.databaseError("Credential has an unknown permission.")
        }
        var state = SyncPermissionTable.initial(.local, own: own, allowRemote: capture.allowRemote)
        if try tables.boundRowsAreFrozen() { state.add(.freeze) }
        let itemID = SyncID.random()
        try tables.save(SyncItemRecord(itemID: itemID, kind: .credential, credentialID: row.id,
                                       payload: SyncRecordPayload(permission: state)))
        try recordSyncCreate(tables, itemID: itemID, row: row, publishing: state.synced)
        row.permission = state.effective.rawValue
    }

    /// The create intent of a credential bound to a new item here, publishing `permission`. Only
    /// creations here are creates: an unbuilt create and its delete cancel out.
    func recordSyncCreate(_ tables: SyncTables, itemID: SyncID, row: CredentialRecord,
                          publishing permission: CredentialPermission) throws {
        let object = try row.snapshotCredential(key: try requireCredentialAuthenticationKey(), validating: false)
        let item = SyncIntentReducer.Item(itemID: itemID, kind: .credential, credentialID: row.id, base: nil)
        try tables.record(SyncIntentReducer.reduce(try tables.pendingIntent(itemID)?.value,
                                                  .create(revision: try SyncObjectCoding.encode(object),
                                                          permission: permission, recycledAt: row.deletedAt),
                                                  item: item), for: SyncItemRecord(itemID: itemID, kind: .credential))
    }

    /// A credential this Mac brings to a binding (`.local`: founding, Start Over, a merge's own
    /// credential), in the binding's transaction, which has stored the library binding first; a `.local`
    /// binding without it is refused. An item not yet published here is a create of the row's current
    /// content and permission, so binding it again replaces both; a published item keeps its intents.
    func recordSyncLocalBinding(_ tables: SyncTables, itemID: SyncID, row: CredentialRecord,
                                publishing permission: CredentialPermission) throws {
        guard try tables.isBound() else { throw SyncStorageError.unavailable }
        guard let record = try tables.itemRecord(itemID), record.payload.applied == nil,
              try tables.builtVersion(itemID) == nil else { return }
        try recordSyncCreate(tables, itemID: itemID, row: row, publishing: permission)
    }

    /// A local change to a credential bound to an item, in the row write's transaction
    /// (`applyLocalSyncChange`). The revision changes only when the person changed content, and keeps
    /// this Mac's own expiry when the person did not change it, so a restriction the row took from an
    /// arrival never enters it. The permission is the table's for the change, with the setting read
    /// before the transaction; `choice` is the permission the person chose, if this was a choice. A
    /// change that would publish nothing new over this Mac's newest version records no intent.
    func captureSyncChange(_ tables: SyncTables, current: CredentialRecord, proposed: CredentialRecord,
                           before: SyncPermissionState, after: SyncPermissionState, choice: CredentialPermission?,
                           capture: SyncCapture) throws {
        guard try tables.isBound(), let record = try tables.itemRecord(credentialID: current.id),
              record.kind == .credential else { return }
        let existing = try tables.pendingIntent(record.itemID)?.value
        // A restore of a credential whose item holds a tombstone moves it to a new item (`restoreSyncItem`).
        if existing == nil, try tables.ownVersion(record)?.contentFormat == SyncItemVersion.tombstoneFormat { return }
        let key = try requireCredentialAuthenticationKey()
        let mine = try tables.ownCredentialObject(record)
        // A withdrawn version is known, though not this Mac's content: a change over it publishes no revision.
        let unknown = try existing == nil && mine == nil && tables.ownVersion(record) == nil
        // A write that leaves every content column as it was (a permission, a recycle, a restore) needs
        // no plaintext; any other is compared as content, since the editor encrypts every field again.
        var proposedObject: BackupSnapshot.Credential?
        var contentChanged = false
        if !Self.keepsContentColumns(current, proposed) {
            let object = try proposed.snapshotCredential(key: key, validating: false)
            proposedObject = object
            contentChanged = try !current.snapshotCredential(key: key, validating: false).hasSameContent(as: object)
        }
        var revision: Data?
        if contentChanged || unknown {
            var object = try proposedObject ?? proposed.snapshotCredential(key: key, validating: false)
            if current.expiresAt == proposed.expiresAt, let mine { object.expiresAt = mine.expiresAt }
            revision = try SyncObjectCoding.encode(object)
        }
        let ownRecycle: String?
        if let existing {
            ownRecycle = existing.recycledAt
        } else if let mine {
            ownRecycle = mine.deletedAt.map { sharedDateFormatter.string(from: $0) }
        } else {
            ownRecycle = proposed.deletedAt
        }
        let recycledAt = current.deletedAt != proposed.deletedAt ? proposed.deletedAt : ownRecycle
        // What this Mac publishes or last published: the pending intent's permission, else its newest
        // version's, built or applied; the synced permission only when it has neither, since that one
        // moves only once a build is confirmed.
        let outbound = existing?.permission ?? (existing == nil ? mine?.permission : nil)
        // A choice that publishes nothing (a toggle with the setting off) stays local, and never marks the permission
        // the intent already carries as chosen (R4 Astra R2-1).
        let chosen = choice.flatMap {
            SyncPermissionTable.published(Self.localChange(choosing: $0, before: before),
                                          allowRemote: capture.allowRemote, state: after, outbound: outbound)
        }
        var permission = chosen
        if permission == nil, contentChanged || recycledAt != ownRecycle || unknown {
            permission = SyncPermissionTable.published(.contentEdit, allowRemote: capture.allowRemote, state: after,
                                                       outbound: outbound)
        }
        if existing == nil, let mine {
            let publishes = contentChanged || permission.map { $0 != mine.permission } == true
                || (recycledAt != nil) != (mine.deletedAt != nil)
            guard publishes else { return try tables.fulfillHideIntentPublishingNothing(record) }
        }
        let change = SyncIntentChange.update(revision: revision, permission: permission, recycledAt: recycledAt)
        var outcome = SyncIntentReducer.reduce(existing, change, item: try tables.intentItem(record))
        if chosen != nil, case .save(var intent) = outcome {
            intent.choosesPermission = true
            if intent.decision != nil { intent.decision?.permission = permission }
            outcome = .save(intent)
        }
        // A change back to the version the intent builds on publishes nothing new (#459 Fable R1-4).
        if case .save(let intent) = outcome, try tables.returnsToBase(intent, record: record) {
            if let pending = try tables.pendingIntent(record.itemID) { try tables.deleteOutbound(sequence: pending.sequence) }
            return try tables.fulfillHideIntentPublishingNothing(record)
        }
        try tables.record(outcome, for: record)
    }

    /// Whether every column that holds the person's content is the same in both rows.
    private static func keepsContentColumns(_ current: CredentialRecord, _ proposed: CredentialRecord) -> Bool {
        current.nameIndex == proposed.nameIndex && current.encryptedDisplayName == proposed.encryptedDisplayName
            && current.encryptedPayload == proposed.encryptedPayload
            && current.encryptedUsageInstructions == proposed.encryptedUsageInstructions
            && current.encryptedPrivateNotes == proposed.encryptedPrivateNotes
            && current.encryptedGroupName == proposed.encryptedGroupName
            && current.encryptedEnvironmentVariable == proposed.encryptedEnvironmentVariable
            && current.payloadKind == proposed.payloadKind && current.expiresAt == proposed.expiresAt
            && current.encryptedOriginalFilename == proposed.encryptedOriginalFilename
            && current.byteSize == proposed.byteSize && current.contentDigest == proposed.contentDigest
            && current.encryptedComponentMetadata == proposed.encryptedComponentMetadata
    }

    /// The permission table's change for a permission the person chose: a Hide, an unhide away from a
    /// Hidden base or Hide intent, or a toggle between Allow and Ask every time.
    private static func localChange(choosing chosen: CredentialPermission,
                                    before: SyncPermissionState) -> SyncPermissionTable.LocalChange {
        if chosen == .hidden { return .hide }
        if before.base == .hidden || before.hasHideIntent { return .unhide(chosen) }
        return .toggle(chosen)
    }

    /// A credential deleted here for good (Delete Permanently, either purge), in the deletion's
    /// transaction: the purge's tombstone is captured as a delete intent. An unbuilt create and its
    /// delete cancel out, leaving nothing, so an item never published owes no tombstone. Returns whether
    /// the item is gone. A credential whose newest version is already a tombstone owes nothing new.
    func captureSyncDeletion(_ tables: SyncTables, _ record: SyncItemRecord) throws -> Bool {
        guard try tables.isBound() else { return false }
        let existing = try tables.pendingIntent(record.itemID)?.value
        if existing == nil, try tables.ownVersion(record)?.contentFormat == SyncItemVersion.tombstoneFormat { return false }
        let outcome = SyncIntentReducer.reduce(existing, .delete, item: try tables.intentItem(record))
        try tables.record(outcome, for: record)
        return try outcome == .cancel && tables.itemRecord(record.itemID) == nil
    }
}

extension SyncTables {
    /// Whether an update would publish exactly the version it builds on, this Mac's newest: the same content,
    /// permission and recycle state. A resolution, a decision's covering version, a create or a deletion always
    /// publishes something, and so does an update on a version this Mac no longer stands on.
    func returnsToBase(_ intent: SyncIntent, record: SyncItemRecord) throws -> Bool {
        // A decision's covering version stays even once a content edit cleared its mark (#467 Fable R1-1 = Astra R1-2),
        // and so does the side of a local-only conflict, which no other Mac holds (#467 Astra R1-3).
        guard intent.action == .update, intent.resolves == nil, intent.decision == nil, try !isCoveringIntent(intent),
              record.payload.permission?.reasons.contains(where: \.isLocalOnly) != true, let base = intent.base,
              let own = try ownVersion(record), own.digest.rawValue == base.digest,
              case .credential(let published)? = try? SyncItemContent(own),
              let encoded = try encodedContent(intent, record: record) else { return false }
        return try SyncObjectCoding.storedCredential(encoded).isIdentical(to: published)
    }

    /// A local change that publishes nothing new, with a Hide intent it may have just recorded (a Hide over a Hidden
    /// version, or an unhide undone before its build): the intent is fulfilled in the change's transaction when the
    /// item's confirmed current version carries Hidden, since no build will confirm one (#467 Astra R1-1 = Fable
    /// R1-2, Fable R2-1). Nothing changes while a version built here awaits confirmation or a decision is open.
    func fulfillHideIntentPublishingNothing(_ record: SyncItemRecord) throws {
        guard try builtVersion(record.itemID) == nil, try pendingIntent(record.itemID) == nil,
              let id = record.credentialID, var bound = try boundRecord(credentialID: id),
              var state = bound.payload.permission, state.hasHideIntent,
              case .credential(let current)? = try record.payload.applied.map({ try SyncItemContent(try $0.version()) }),
              state.fulfillHideIntent(confirmedCurrent: current.permission) else { return }
        bound.payload.permission = state
        try save(bound)
    }

    /// Whether the bound rows carry the `freeze` reason. A freeze gives it to every bound row at once
    /// (`Vault.setSyncFreeze`), so the first one, opened before it is read, tells.
    func boundRowsAreFrozen() throws -> Bool {
        guard let id = try String.fetchOne(db, sql: """
            SELECT "credential_id" FROM "sync_records" WHERE "credential_id" IS NOT NULL ORDER BY "item_id" LIMIT 1
            """) else { return false }
        return try boundRecord(credentialID: id)?.permission().contains(.freeze) == true
    }
}

extension Vault {
    /// Use Allow from other Macs for a local change, read inside its exclusive change and before its
    /// transaction, as the apply reads it: the read takes the device lock. A Mac in no library reads
    /// nothing, and a value that does not read on publishes as off.
    func syncCapture() -> SyncCapture {
        guard let store = try? store,
              let libraryID = (try? store.db.read { db in try store.syncTables(in: db)?.boundLibraryID() }) ?? nil
        else { return .unread }
        return SyncCapture(allowRemote: (try? syncAllowRemote(libraryID: libraryID)) == .on)
    }
}
