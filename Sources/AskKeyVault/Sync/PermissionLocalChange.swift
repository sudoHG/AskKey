import AskKeyBroker
import CryptoKit
import Foundation
import GRDB

/// What a local write means for the permission of a credential bound to an item. The
/// writer says it; the store never infers a choice from the shape of a row.
enum SyncLocalWrite: Equatable, Sendable {
    /// An ordinary write: its permission is a choice only when it differs from the row's.
    case save
    /// The person's own permission selection, such as the inspector's, or an editor save
    /// that changed the permission and nothing else: always a choice, so selecting the
    /// permission a cap already shows sets the base, and Hidden is a Hide.
    case permissionChoice
}

extension VaultStore {
    /// The rules for a local change to a credential bound to an item (credential-sync
    /// spec → Permissions → Under a reason and Explicit Hide), run inside the row write's
    /// transaction by every local writer: the management writes `performCredentialMutation`
    /// and the Recycle Bin make, group deletion, and agent writes. A credential bound to
    /// no item, or a library before 0004, is changed exactly as before.
    ///
    /// - A permission choice, or a write whose permission differs from the row's, is a
    ///   local permission change: it sets the base, a Hide also records the Hide intent,
    ///   and an unhide clears it. Any other write keeps the base, so saving an editor
    ///   during a freeze does not turn an Allow base into the Ask every time the row shows.
    /// - While a hold, a published conflict or a collision is open, only a Hide, a
    ///   permission choice of Hidden, is taken; every other change throws `refusal`.
    ///   During a local-only conflict, edits to this Mac's revision and a Hide are taken
    ///   and keep the reason; another permission choice, a recycle or a restore throws.
    /// - Once the binding has ended, or its row is gone, no thaw comes any more, so a permission choice also ends the freeze
    ///   on its row.
    /// - The proposed row gets the effective permission, so it never holds a base that a
    ///   stricter reason caps.
    /// - On a member, the change updates the item's intent (`captureSyncChange`), with Use
    ///   Allow from other Macs as `capture` read it before the transaction.
    func applyLocalSyncChange(_ db: Database, current: CredentialRecord, proposed: inout CredentialRecord,
                              write: SyncLocalWrite = .save,
                              refusal: VaultError = .credentialSyncDecisionPending,
                              capture: SyncCapture = .unread) throws {
        guard let tables = try syncTables(in: db),
              var record = try tables.boundRecord(credentialID: current.id) else { return }
        var state = try record.permission()
        let before = state
        guard let chosen = CredentialPermission(rawValue: proposed.permission) else {
            throw VaultError.databaseError("Credential has an unknown permission.")
        }
        let isChoice = write == .permissionChoice
        if state.localChangeLimit == .choicesAndHide, !(isChoice && chosen == .hidden) { throw refusal }
        if state.localChangeLimit == .localOnlyConflict {
            let lifecycle: Bool = current.deletedAt != proposed.deletedAt
            let otherChoice: Bool = (isChoice || proposed.permission != current.permission) && chosen != .hidden
            if lifecycle || otherChoice { throw refusal }
        }
        let choice = isChoice || proposed.permission != current.permission ? chosen : nil
        if choice != nil {
            state.choose(chosen)
            if try !tables.isBound() { state.removeAll(.freeze) }
        }
        proposed.permission = state.effective.rawValue
        record.payload.permission = state
        try tables.save(record)
        try captureSyncChange(tables, current: current, proposed: proposed, before: before, after: state,
                              choice: choice, capture: capture)
        // The revision keeps the person's expiry; the row keeps every open conflict's shorter one (Astra R2-3).
        if state.localChangeLimit == .localOnlyConflict, let original = try tables.itemRecord(credentialID: current.id) {
            let mine = SyncRowLimits(deletedAt: proposed.deletedAt, expiresAt: proposed.expiresAt)
            proposed.expiresAt = try tables.foldingOpenDecisions(of: original, into: mine, now: Date()).expiresAt
        }
    }

    /// A permanent deletion is refused while a hold, a conflict, local-only included, or a
    /// collision is open, as every change other than Hide is.
    func requireLocalSyncRemoval(_ db: Database, credentialID: String,
                                 refusal: VaultError = .credentialSyncDecisionPending) throws {
        guard try allowsLocalSyncRemoval(db, credentialID: credentialID) else { throw refusal }
    }

    /// Whether a hold, a conflict or a collision is open on the credential, so a permanent
    /// deletion, and every local change other than Hide unless the only open conflicts are
    /// local-only, would be refused. A bound row that does not open counts.
    func isSyncDecisionPending(_ db: Database, credentialID: String) throws -> Bool {
        try !allowsLocalSyncRemoval(db, credentialID: credentialID)
    }

    /// Whether a permanent deletion, the person's or a purge's, may remove the credential:
    /// not while a hold, a conflict, local-only included, or a collision is open. A bound
    /// row that does not open counts as undecided.
    func allowsLocalSyncRemoval(_ db: Database, credentialID: String) throws -> Bool {
        guard let tables = try syncTables(in: db) else { return true }
        do {
            guard let record = try tables.boundRecord(credentialID: credentialID) else { return true }
            return try record.permission().localChangeLimit == .none
        } catch SyncStorageError.rowRefused {
            return false
        }
    }
}

extension Vault {
    /// Refuses an agent write before it requests approval while a decision is open on a
    /// credential it would change, so no approval is asked for a write that cannot commit.
    /// The commit transaction checks again (`applyLocalSyncChange`).
    func requireNoSyncDecision(credentialIDs: [String]) throws {
        let store = try store
        let pending = try store.db.read { db in
            try credentialIDs.contains { try store.isSyncDecisionPending(db, credentialID: $0) }
        }
        if pending { throw VaultError.credentialUnavailable }
    }

    /// `requireNoSyncDecision` for a write `request` that may be a retransmission: refused, it also ends the
    /// approval an earlier submission of the same operation still waits on, so nobody approves a write that cannot
    /// commit (#455 Fable R1-10). Other requests and approvals for the credential stay.
    func requireNoSyncDecision(credentialIDs: [String], retransmitting request: BrokerApprovalOperationRequest) throws {
        do {
            try requireNoSyncDecision(credentialIDs: credentialIDs)
        } catch {
            if let pending = approvalRequests.pendingRequests().first(where: { $0.request.operationID == request.operationID }) {
                _ = try? approvalRequests.cancel(requestID: pending.requestID, capability: pending.capability,
                                                 operationRequest: request)
            }
            throw error
        }
    }

    /// What an editor save means. A save that changes the permission and nothing else is
    /// the person's choice, so a Hide made in the editor is taken while a decision is
    /// open; a save that also changes content stays an ordinary one, so the Hide never
    /// carries other changes past the limit. Fields are compared as plaintext, because
    /// the editor encrypts every field again.
    func editorWrite(_ proposed: CredentialRecord, replacing stored: CredentialRecord,
                     key: SymmetricKey) throws -> SyncLocalWrite {
        guard proposed.permission != stored.permission else { return .save }
        func content(_ record: CredentialRecord) throws -> [Data?] {
            let sealed = [record.encryptedDisplayName, record.encryptedPayload, record.encryptedUsageInstructions,
                          record.encryptedPrivateNotes, record.encryptedGroupName, record.encryptedEnvironmentVariable,
                          record.encryptedOriginalFilename, record.encryptedComponentMetadata]
            let texts = [record.id, record.payloadKind, record.expiresAt, record.createdAt, record.deletedAt,
                         record.byteSize.map(String.init)]
            return try sealed.map { try $0.map { try VaultCrypto.decryptData($0, using: key) } }
                + texts.map { $0.map { Data($0.utf8) } } + [record.nameIndex, record.contentDigest]
        }
        return try content(proposed) == content(stored) ? .permissionChoice : .save
    }
}
