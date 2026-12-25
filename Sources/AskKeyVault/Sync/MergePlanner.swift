import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// Applies the plan rules in one read (credential-sync spec → Joining and the merge plan → Plan rules). It opens one
/// credential of either side at a time, and keeps names, IDs, digests and settings of them.
struct SyncMergePlanner {
    /// A credential of the library that takes its name here.
    private struct Offered {
        let item: SyncID
        let name: String
        let content: Data
        let permission: CredentialPermission
        let limits: SyncRowLimits
        let group: String?
        /// In the library's Recycle Bin, or put into the one here by an open branch.
        var isRecycled: Bool
        var isTaken = false
    }

    /// A credential here.
    private struct Own {
        let id: String
        let name: String
        let limits: SyncRowLimits
        let group: String?
        let permission: CredentialPermission
        /// The library has deleted the item that this was in an earlier membership.
        let isDeletedThere: Bool
        var normalized: String { CredentialName.normalized(name) }
    }

    private enum Place {
        /// The library's credential of this normalized name.
        case offered(String)
        case name(String)
    }

    let store: VaultStore
    let tables: SyncTables
    let key: SymmetricKey
    let inventory: SyncMergeInventory
    /// By normalized name.
    private var offered: [String: Offered] = [:]
    private var deleted: Set<SyncID> = []
    /// The names of versions that wait for a decision or a final head.
    private var heldNames: Set<String> = []
    private var ownNames: Set<String> = []
    private var assignedNames: Set<String> = []
    /// The `mergeDigest` of each credential here that a comparison needed.
    private var ownDigests: [String: Data] = [:]

    init(store: VaultStore, tables: SyncTables, key: SymmetricKey, inventory: SyncMergeInventory) {
        self.store = store
        self.tables = tables
        self.key = key
        self.inventory = inventory
    }

    mutating func plan() throws -> SyncMergePlan {
        let local = try tables.mergeLocalState(vaultKey: key)
        var plan = SyncMergePlan(binding: inventory.binding, digests: .init(remote: inventory.digest, local: local.digest))
        plan.newerRecords = inventory.newerRecords
        plan.decisionsEnding = try tables.decisionsEnding(joining: inventory.libraryID)
        try readLibrary(&plan)
        let own = try readOwn(local.permissions).sorted { ($0.normalized, $0.id) < ($1.normalized, $1.id) }
        ownNames = Set(own.map(\.normalized))
        // What is in use goes before the Recycle Bin, and there each own name before any candidate.
        for isRecycled in [false, true] {
            let side = own.filter { ($0.limits.deletedAt != nil) == isRecycled }
            var others: [Own] = []
            for credential in side {
                if let match = offered[credential.normalized], try matches(match, credential) {
                    try pair(credential, with: credential.normalized, &plan)
                } else {
                    others.append(credential)
                }
            }
            for credential in others {
                switch try place(credential) {
                case .offered(let name): try pair(credential, with: name, &plan)
                case .name(let name): try add(credential, as: name, &plan)
                }
            }
        }
        plan.addedHere = offered.values.count { !$0.isTaken }
        plan.same = offered.count - plan.addedHere
        return plan
    }

    // MARK: The library

    private mutating func readLibrary(_ plan: inout SyncMergePlan) throws {
        var applied: [SyncID: SyncVersionVector] = [:]
        var groups: [SyncMergePlan.Arrival] = [], credentials = groups, cleanups = groups
        var branches: [(item: SyncID, origin: SyncID?, vector: SyncVersionVector, recycles: Bool)] = []
        for record in inventory.records {
            try autoreleasepool {
                let version = try inventory.item(record, tables).version
                // What does not validate is set aside by Receiving, which this leaves it to.
                guard let content = try? SyncItemContent(version) else { return }
                switch record.verdict {
                case .setAside: return
                case .held, .staged:
                    if case .credential(let credential) = content { heldNames.insert(CredentialName.normalized(credential.name)) }
                    if content == .newer {
                        plan.newerRecords += 1
                    } else if version.kind != .group {
                        plan.removedMacChanges += 1
                    }
                    return
                case .eligible: break
                }
                switch (version.kind, content) {
                case (_, .newer): plan.newerRecords += 1
                case (.group, .group(let name, let isPresent)):
                    groups.append(.init(item: version.itemID, outcomes: [.applied]))
                    if isPresent { plan.libraryGroups.insert(CredentialName.normalized(name)) }
                case (.credential, .credential(let credential)):
                    let name = CredentialName.normalized(credential.name)
                    guard offered[name] == nil else {
                        // The lower record name has it, as in Receiving.
                        return credentials.append(.init(item: version.itemID, outcomes: [.collision]))
                    }
                    let limits = content.limits(now: .distantPast)
                    offered[name] = Offered(item: version.itemID, name: credential.name, content: credential.mergeDigest,
                                            permission: credential.permission, limits: limits, group: credential.groupName,
                                            isRecycled: limits.deletedAt != nil)
                    applied[version.itemID] = version.vector
                    credentials.append(.init(item: version.itemID, outcomes: [.applied]))
                case (.credential, _):
                    deleted.insert(version.itemID)
                    applied[version.itemID] = version.vector
                    credentials.append(.init(item: version.itemID, outcomes: [.applied]))
                case (.branch, _) where version.meaning == .cleanup:
                    cleanups.append(.init(item: version.itemID, outcomes: [.closedBranch]))
                case (.branch, _):
                    let recycles = content.limits(now: .distantPast).deletedAt != nil
                    branches.append((version.itemID, version.originID, version.vector, recycles))
                case (.group, _): return
                }
            }
        }
        plan.arrivals = groups + credentials
        var recycled: Set<SyncID> = []
        for branch in branches {
            // Without its original here, it stays staged.
            guard let origin = branch.origin, let vector = applied[origin] else { continue }
            plan.arrivals.append(.init(item: branch.item, outcomes: [.conflict, .ignored]))
            guard vector.compare(branch.vector) != .dominates else { continue }
            plan.openConflicts += 1
            // While its conflict is open, the credential is recycled here as well.
            if branch.recycles { recycled.insert(origin) }
        }
        for (name, credential) in offered where recycled.contains(credential.item) { offered[name]?.isRecycled = true }
        plan.arrivals += cleanups
    }

    // MARK: This Mac

    private func readOwn(_ permissions: [String: CredentialPermission]) throws -> [Own] {
        try permissions.keys.sorted().map { id in
            try autoreleasepool {
                let row = try store.storedPermission(tables.db, credentialID: id).record
                let item = try tables.ifReadable { try mappedItem(id) } ?? nil
                return Own(id: id, name: try VaultCrypto.decrypt(row.encryptedDisplayName, using: key),
                           limits: .init(deletedAt: row.deletedAt, expiresAt: row.expiresAt),
                           group: try row.encryptedGroupName.map { try VaultCrypto.decrypt($0, using: key) },
                           permission: try requirePermission(permissions[id]),
                           isDeletedThere: item.map(deleted.contains) ?? false)
            }
        }
    }

    /// The item that the credential was in, if that was in this library: another library's item may have the same ID.
    private func mappedItem(_ credentialID: String) throws -> SyncID? {
        guard let record = try tables.itemRecord(credentialID: credentialID) else { return nil }
        let library = try record.payload.applied?.version().libraryID.rawValue ?? record.payload.server?.library
            ?? tables.builtVersion(record.itemID)?.value.version().libraryID.rawValue
        return library == inventory.libraryID.rawValue ? record.itemID : nil
    }

    private func content(_ own: Own) throws -> BackupSnapshot.Credential {
        try store.storedPermission(tables.db, credentialID: own.id).record.snapshotCredential(key: key, validating: false)
    }

    private mutating func matches(_ other: Offered, _ own: Own) throws -> Bool {
        guard !other.isTaken else { return false }
        let digest = try ownDigests[own.id] ?? autoreleasepool { try content(own).mergeDigest }
        ownDigests[own.id] = digest
        return digest == other.content
    }

    /// Where a credential goes whose own name does not match: to an identical one of the library under a candidate for its
    /// name, up to the first that is free, or else to that name.
    private mutating func place(_ own: Own) throws -> Place {
        let isTaken = offered[own.normalized] != nil
        guard isTaken || heldNames.contains(own.normalized) else { return .name(own.name) }
        let mac = Self.nameInCandidates(inventory.ownName)
        // Each taken name blocks at most one candidate.
        for number in 1...(offered.count + heldNames.count + ownNames.count + assignedNames.count + 1) {
            let name = try BackupImportPlanner.candidate(for: own.name, suffix: number == 1 ? "(\(mac))" : "(\(mac) \(number))")
            let normalized = CredentialName.normalized(name)
            if let other = offered[normalized] {
                if isTaken, try matches(other, own) { return .offered(normalized) }
            } else if [heldNames, ownNames, assignedNames].allSatisfy({ !$0.contains(normalized) }) {
                return .name(name)
            }
        }
        throw BackupImportError.invalidRenameSuffix
    }

    /// A Mac's name may hold characters that a credential's may not, such as the joiner in an emoji.
    static func nameInCandidates(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        let name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mac" : name
    }

    /// The credential is the library's of this name. One in use here is linked to it. One in the Recycle Bin is given up, and
    /// the library's arrives as on a Mac that has none.
    private mutating func pair(_ own: Own, with name: String, _ plan: inout SyncMergePlan) throws {
        guard let other = offered[name] else { return }
        offered[name]?.isTaken = true
        guard own.limits.deletedAt == nil else {
            plan.givenUp.append(own.id)
            if !other.isRecycled { plan.restoredHere.append(other.name) }
            return
        }
        plan.links.append(.init(credentialID: own.id, item: other.item, name: other.name, permission: own.permission))
        if own.normalized != name { plan.renamed.append(.init(from: own.name, to: other.name)) }
        if other.isRecycled { plan.recycledHere.append(other.name) }
        var settings: [SyncMergePlan.Setting] = []
        if own.permission != other.permission { settings.append(.permission(here: own.permission, library: other.permission)) }
        if own.limits.expiresAt != other.limits.expiresAt,
           let earlier = try own.limits.folding(other.limits).expiresAt.flatMap(sharedDateFormatter.date(from:)) {
            settings.append(.expiry(earlier))
        }
        if own.group.map(CredentialName.normalized) != other.group.map(CredentialName.normalized) { settings.append(.group(other.group)) }
        if !settings.isEmpty { plan.differing.append(.init(name: other.name, settings: settings)) }
    }

    private mutating func add(_ own: Own, as name: String, _ plan: inout SyncMergePlan) throws {
        assignedNames.insert(CredentialName.normalized(name))
        let moves = own.limits.deletedAt == nil && own.isDeletedThere
        plan.additions.append(.init(credentialID: own.id, name: name == own.name ? nil : name, isRecycled: moves))
        plan.joining += 1
        if name != own.name { plan.renamed.append(.init(from: own.name, to: name)) }
        if moves { plan.recycledHere.append(name) }
        try autoreleasepool {
            var object = try content(own)
            object.name = name
            let encoded = try SyncObjectCoding.encode(object)
            let denied = DeliveryEnvironmentPolicy.firstDenied(object.components.map(\.delivery))
            if !SyncTables.isValidContent(encoded) {
                plan.notSynced.append(.init(name: name, reason: .invalid, deniedMapping: denied))
            } else if !SyncWriterCap.fits(vectorCount: SyncWriterCap.vectorCount(base: nil, writer: inventory.ownDevice),
                                          contentCount: encoded.count) {
                plan.notSynced.append(.init(name: name, reason: .tooLarge, deniedMapping: nil))
            }
        }
    }

    private func requirePermission(_ permission: CredentialPermission?) throws -> CredentialPermission {
        guard let permission else { throw VaultError.databaseError("Credential has an unknown permission.") }
        return permission
    }
}
