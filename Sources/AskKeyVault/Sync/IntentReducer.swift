import AskKeyDevices
import Foundation
import GRDB

/// One local change, as capture hands it to the reducer.
enum SyncIntentChange: Equatable {
    /// A credential or group created here, on a new item.
    case create(revision: Data, permission: CredentialPermission?, recycledAt: String?)
    /// A later change: `revision` only when content changed, `permission` only when the change
    /// publishes one, and the recycle state this Mac now has.
    case update(revision: Data?, permission: CredentialPermission?, recycledAt: String?)
    /// Deleted here for good.
    case delete
}

/// The intent reducer (credential-sync spec → Sending → Intents). Each item has at most one pending
/// intent. A later change keeps the base, replaces the revision if content changed, and replaces the
/// permission and recycle state; a delete overrides the rest, and an unbuilt create and delete cancel
/// out. A pure function of the stored intent and the change.
enum SyncIntentReducer {
    enum Outcome: Equatable {
        /// Nothing to record.
        case unchanged
        case save(SyncIntent)
        /// An unbuilt create and its delete cancel out: the item was never published.
        case cancel
    }

    /// The item an intent is for.
    struct Item {
        let itemID: SyncID
        let kind: SyncItemKind
        let credentialID: String?
        /// This Mac's newest version of the item, the base of a new intent; nil when it has none.
        let base: SyncVersionReference?
    }

    static func reduce(_ existing: SyncIntent?, _ change: SyncIntentChange, item: Item) -> Outcome {
        guard var intent = existing else { return first(change, item: item) }
        let later: (revision: Data?, permission: CredentialPermission?, recycledAt: String?)
        switch change {
        case .create(let revision, let permission, let recycledAt): later = (revision, permission, recycledAt)
        case .update(let revision, let permission, let recycledAt): later = (revision, permission, recycledAt)
        case .delete:
            if intent.action == .create { return .cancel }
            intent.action = .delete
            intent.revision = nil
            intent.permission = nil
            intent.recycledAt = nil
            intent.decision = nil
            return .save(intent)
        }
        // A credential deleted for good takes no later change; its item is done here.
        guard intent.action != .delete else { return .unchanged }
        if let revision = later.revision {
            intent.revision = revision
            intent.decision = nil
            intent.choosesPermission = nil
        } else if intent.decision != nil {
            // A decision's content stays the decision's; this change of the recycle state is the person's, and so is a
            // permission they choose (`captureSyncChange`).
            intent.decision?.recycledAt = later.recycledAt
        }
        if let permission = later.permission { intent.permission = permission }
        intent.recycledAt = later.recycledAt
        return .save(intent)
    }

    /// The first change since the item's last build. Only a creation here is a create; an item with no
    /// base otherwise is one this Mac holds without knowing its version, so an update publishes its
    /// whole content on no base, and a delete is a tombstone on no base, never a cancel. Either meets
    /// the library's version as a conflict, and the mapping and its deletion marker stay.
    private static func first(_ change: SyncIntentChange, item: Item) -> Outcome {
        func intent(_ action: SyncIntent.Action, _ revision: Data?, _ permission: CredentialPermission?,
                    _ recycledAt: String?) -> SyncIntent {
            SyncIntent(itemID: item.itemID.rawValue, kind: item.kind.rawValue, credentialID: item.credentialID,
                       base: action == .create ? nil : item.base, action: action, revision: revision,
                       permission: permission, recycledAt: recycledAt)
        }
        switch change {
        case .create(let revision, let permission, let recycledAt):
            return .save(intent(.create, revision, permission, recycledAt))
        case .update(let revision, let permission, let recycledAt):
            return .save(intent(.update, revision, permission, recycledAt))
        case .delete:
            return .save(intent(.delete, nil, nil, nil))
        }
    }
}

extension SyncTables {
    /// Records a reduced intent for `record`. A cancelled create leaves nothing: its intent goes and, as
    /// the item was never published, so does its record, so no tombstone is owed for it.
    func record(_ outcome: SyncIntentReducer.Outcome, for record: SyncItemRecord) throws {
        switch outcome {
        case .unchanged: return
        case .save(let intent):
            try saveIntent(intent)
            noteChange()
        case .cancel:
            if let pending = try pendingIntent(record.itemID) { try deleteOutbound(sequence: pending.sequence) }
            if record.payload.applied == nil, try builtVersion(record.itemID) == nil {
                try delete(.records, where: ["item_id": record.itemID.rawValue])
            }
        }
    }

    /// The reducer's view of `record`, with this Mac's newest version as the base.
    func intentItem(_ record: SyncItemRecord) throws -> SyncIntentReducer.Item {
        SyncIntentReducer.Item(itemID: record.itemID, kind: record.kind, credentialID: record.credentialID,
                               base: try ownVersion(record).map(SyncVersionReference.init))
    }
}
