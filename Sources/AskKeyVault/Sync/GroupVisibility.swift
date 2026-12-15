import Foundation
import GRDB

/// Which groups agents see (credential-sync spec → Receiving → Groups; ADR 0017 → Groups). A
/// group received from another Mac is shown to agents only while it has a visible member, so
/// partial delivery never exposes a group whose only members are Hidden; the item flag set for
/// groups created here lets an empty group appear in the catalog and agent organization. A
/// name that no group item names, such as every group on a Mac that never founded or joined a
/// library, counts as created here. The App shows every stored group either way.
extension VaultStore {
    /// The normalized group names that only group items received from other Macs name, read in
    /// the caller's transaction; empty before 0004.
    func remoteOnlyGroupNames(_ db: Database) throws -> Set<String> {
        guard let tables = try syncTables(in: db) else { return [] }
        var remote = Set<String>()
        var local = Set<String>()
        for record in try tables.itemRecords(kind: .group) {
            let names = try tables.groupNames(record).map(CredentialName.normalized)
            if record.payload.createdHere == true { local.formUnion(names) } else { remote.formUnion(names) }
        }
        return remote.subtracting(local)
    }
}

extension AgentOrganizationSnapshot {
    /// Whether agents see `group`: one with an active member that is not Hidden, or one with no
    /// member at all unless only remote group items name it. A group whose members are all
    /// Hidden or recycled is not shown.
    func isAgentVisible(_ group: String, assignments: [String: String]) -> Bool {
        let normalized = CredentialName.normalized(group)
        let members = records.filter { assignments[$0.id].map(CredentialName.normalized) == normalized }
        if members.isEmpty { return !remoteOnlyGroups.contains(normalized) }
        return members.contains { $0.deletedAt == nil && $0.permission != CredentialPermission.hidden.rawValue }
    }
}
