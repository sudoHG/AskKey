import AskKeyDevices
import Foundation
import GRDB

/// Step 6 for group versions (credential-sync spec → Receiving → Groups; Conflicts →
/// Automatic resolutions). A group from another Mac enters the stored group list; groups confer
/// no authority, so a version needs no restriction and records no event. Same-named groups
/// collapse into one entry. `present` false removes the group from the stored list only, and
/// credentials keep their group until their own versions change it. Concurrent versions keep
/// the group: while a conflict is open, every present side names it, until a resolution
/// decides. Agents see a group only once it has a visible member, unless it was created here
/// (`GroupVisibility.swift`).
extension SyncApplyTransaction {
    mutating func group(_ record: SyncItemRecord?) throws -> SyncApplyOutcome {
        // Other content waits while frozen, and a group has no restriction to apply alone.
        if environment.frozen { return .restricted }
        var record = record ?? SyncItemRecord(itemID: version.itemID, kind: .group)
        let before = try tables.groupNames(record)
        let outcome: SyncApplyOutcome
        // Compared with this Mac's newest version, sent or not: a pending change here is never replaced.
        switch try tables.ownNewest(record).arrival(version, ownDevice: environment.ownDevice) {
        case .ignore: return .ignored
        case .apply:
            let open = try (record.payload.conflicts ?? []).filter {
                let conflicting = try $0.version()
                return !version.resolves.contains(conflicting.digest)
                    && version.vector.compare(conflicting.vector) != .dominates
            }
            record.payload.conflicts = open.isEmpty ? nil : open
            try record.apply(item)
            outcome = .applied
        case .conflict:
            let known = try (record.payload.conflicts ?? []).map { try $0.version() }
            if known.contains(where: { $0.vector.compare(version.vector) == .dominates || $0.digest == version.digest }) {
                return .ignored
            }
            let open = try (record.payload.conflicts ?? []).filter {
                version.vector.compare(try $0.version().vector) != .dominates
            }
            record.payload.conflicts = open + [SyncStoredVersion(item)]
            outcome = .conflict
        }
        try tables.save(record)
        try updateStoredGroups(removing: before, adding: try tables.groupNames(record), of: record.itemID)
        return outcome
    }

    /// Updates the stored group list in the arrival's transaction. A removed name goes, in every
    /// spelling that normalizes alike, unless another group item still names it; an added name
    /// is stored unless a name that normalizes alike already is, in the spelling a credential's
    /// group already has when one does.
    private mutating func updateStoredGroups(removing before: [String], adding after: [String], of itemID: SyncID) throws {
        if try store.updateSyncStoredGroups(tables, removing: before, adding: after, of: itemID) { groupsChanged = true }
    }

    /// The spelling this Mac already uses for the group `name` names, so names that normalize
    /// alike stay one group in the stored list, in every credential's assignment and in the
    /// catalog: the stored list's, else another credential's group. Nil when none normalizes
    /// alike. Only the apply path uses it; local writes keep the spelling the person chose.
    func existingGroupSpelling(_ name: String, excluding credentialID: String?) throws -> String? {
        let normalized = CredentialName.normalized(name)
        let stored = try CredentialGroupsConfig.read(db, vaultKey: try store.requireCredentialAuthenticationKey())
        if let spelling = stored.sorted().first(where: { CredentialName.normalized($0) == normalized }) { return spelling }
        return try assignedGroupSpelling(name, excluding: credentialID)
    }

    private func assignedGroupSpelling(_ name: String, excluding credentialID: String?) throws -> String? {
        try store.assignedSyncGroupSpelling(db, name, excluding: credentialID)
    }
}

extension VaultStore {
    /// Updates the stored group list in the caller's transaction for a group item whose names went from
    /// `before` to `after` (see `updateStoredGroups`); returns whether the list changed. A departure's
    /// withdrawal uses it too (`HeldCovered.swift`).
    func updateSyncStoredGroups(_ tables: SyncTables, removing before: [String], adding after: [String],
                                of itemID: SyncID) throws -> Bool {
        let db = tables.db
        let key = try requireCredentialAuthenticationKey()
        let stored = try CredentialGroupsConfig.read(db, vaultKey: key)
        var names = stored
        let kept = Set(after.map(CredentialName.normalized))
        var others = Set<String>()
        for record in try tables.readableRecords(kind: .group) where record.itemID != itemID {
            others.formUnion(try tables.groupNames(record).map(CredentialName.normalized))
        }
        for name in before.map(CredentialName.normalized) where !kept.contains(name) && !others.contains(name) {
            names.removeAll { CredentialName.normalized($0) == name }
        }
        for name in after where !names.contains(where: { CredentialName.normalized($0) == CredentialName.normalized(name) }) {
            names.append(try assignedSyncGroupSpelling(db, name, excluding: nil) ?? name)
        }
        guard Set(names) != Set(stored) else { return false }
        try CredentialGroupsConfig.write(names, db, vaultKey: key)
        return true
    }

    /// The group spelling of the first credential, by ID, whose group normalizes like `name`.
    func assignedSyncGroupSpelling(_ db: Database, _ name: String, excluding credentialID: String?) throws -> String? {
        let key = try requireCredentialAuthenticationKey()
        let normalized = CredentialName.normalized(name)
        // One row at a time, because each has its credential's content.
        let rows = try CredentialRecord.order(Column("id")).fetchCursor(db)
        while let fetched = try rows.next() {
            guard fetched.id != credentialID, let sealed = try authenticatedCredential(fetched).encryptedGroupName else { continue }
            let group = try VaultCrypto.decrypt(sealed, using: key)
            if CredentialName.normalized(group) == normalized { return group }
        }
        return nil
    }
}
