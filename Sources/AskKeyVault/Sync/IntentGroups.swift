import AskKeyBroker
import AskKeyDevices
import Foundation
import GRDB

/// Group intents (credential-sync spec → Sending → Local changes; Receiving → Groups). A group created
/// here gets its own item with the `createdHere` flag, so removing a remote group of the same name never
/// drops it, and an empty group created here, an agent's `create_group` of a remote-only name included,
/// is shown to agents. A deletion publishes `present` false for every group item that names the group;
/// its credentials each get their own intent from the writes that ungroup them. Names that normalize
/// alike are one group.
extension VaultStore {
    /// A group created here, in the transaction that stores it. An item created here that already
    /// names it keeps it, presenting it again if it was removed; otherwise a new item is created.
    func captureSyncGroupCreation(_ db: Database, name: String) throws {
        guard let tables = try syncCaptureTables(db) else { return }
        let normalized = CredentialName.normalized(name)
        for record in try tables.itemRecords(kind: .group) where record.payload.createdHere == true {
            guard let group = try tables.ownGroup(record), CredentialName.normalized(group.name) == normalized else { continue }
            if group.present { return }
            let change = SyncIntentChange.update(revision: try SyncObjectCoding.encodeGroup(name: name, present: true),
                                                 permission: nil, recycledAt: nil)
            try tables.record(SyncIntentReducer.reduce(try tables.pendingIntent(record.itemID)?.value, change,
                                                       item: try tables.intentItem(record)), for: record)
            return
        }
        var payload = SyncRecordPayload()
        payload.createdHere = true
        let record = SyncItemRecord(itemID: .random(), kind: .group, payload: payload)
        try tables.save(record)
        let change = SyncIntentChange.create(revision: try SyncObjectCoding.encodeGroup(name: name, present: true),
                                             permission: nil, recycledAt: nil)
        try tables.record(SyncIntentReducer.reduce(nil, change, item: try tables.intentItem(record)), for: record)
    }

    /// A group deleted here, in the transaction that removes it: every group item whose own newest
    /// version presents it publishes `present` false, and one created here and never published is
    /// removed with its create.
    func captureSyncGroupRemoval(_ db: Database, name: String) throws {
        guard let tables = try syncCaptureTables(db) else { return }
        let normalized = CredentialName.normalized(name)
        for record in try tables.itemRecords(kind: .group) {
            guard let group = try tables.ownGroup(record), group.present,
                  CredentialName.normalized(group.name) == normalized else { continue }
            let existing = try tables.pendingIntent(record.itemID)?.value
            let change: SyncIntentChange = existing?.action == .create ? .delete
                : .update(revision: try SyncObjectCoding.encodeGroup(name: group.name, present: false),
                          permission: nil, recycledAt: nil)
            try tables.record(SyncIntentReducer.reduce(existing, change, item: try tables.intentItem(record)), for: record)
        }
    }

    /// An agent organization's groups, in its order, in its commit's transaction: `create_group`
    /// creates, `delete_group` removes, and `rename_group` removes the old name and creates the new
    /// one, in the spelling the commit stored. Moves change only credentials, whose intents their
    /// row writes record.
    func captureSyncOrganization(_ db: Database, _ frozen: FrozenAgentOrganization) throws {
        guard try syncCaptureTables(db) != nil, case .organize(let operations) = frozen.request.action else { return }
        func stored(_ raw: String) throws -> String {
            let display = try CredentialName.displayName(from: raw)
            return frozen.finalGroupNames.first { CredentialName.normalized($0) == CredentialName.normalized(display) }
                ?? display
        }
        for operation in operations {
            switch operation {
            case .move: continue
            case .createGroup(let name): try captureSyncGroupCreation(db, name: try stored(name))
            case .renameGroup(let from, let to):
                try captureSyncGroupRemoval(db, name: try CredentialName.displayName(from: from))
                try captureSyncGroupCreation(db, name: try stored(to))
            case .deleteGroup(let name): try captureSyncGroupRemoval(db, name: try CredentialName.displayName(from: name))
            }
        }
    }
}
