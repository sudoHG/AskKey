import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// What a merge would do with what is here and what the library has (credential-sync spec → Joining and the merge plan →
/// Plan rules). A commit does exactly this, or nothing if either has changed since. It holds names and no value, and
/// printing, interpolating or dumping it shows only the counts. Equal digests give the same plan.
package struct SyncMergePlan: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package struct Rename: Equatable, Sendable {
        package let from: String
        package let to: String
    }

    /// A setting of a linked pair that differs. A different recycle state is in `recycledHere` instead.
    package enum Setting: Equatable, Sendable {
        /// The stricter one applies in the library. `permissionHere` says which one does on this Mac.
        case permission(here: CredentialPermission, library: CredentialPermission)
        /// The earlier one, which applies.
        case expiry(Date)
        /// The library's, which applies; nil for none.
        case group(String?)

        /// The permission on this Mac after the merge, with Use Allow from other Macs on or off; nil for another setting.
        package func permissionHere(allowRemote: Bool) -> CredentialPermission? {
            guard case .permission(let here, let library) = self else { return nil }
            return SyncPermissionTable.initial(.link(remote: library), own: here, allowRemote: allowRemote).effective
        }
    }

    package struct Difference: Equatable, Sendable {
        package let name: String
        /// Each at most once, in the order of the cases.
        package let settings: [Setting]
    }

    package struct NotSynced: Equatable, Sendable {
        package let name: String
        /// `invalid` or `tooLarge`, as `syncOutboundStatus` says after the commit.
        package let reason: SyncNotSyncedReason
        /// The delivery mapping that keeps it here until the person changes it.
        package let deniedMapping: String?
    }

    /// The library's credentials that this Mac does not have.
    package internal(set) var addedHere = 0
    /// This Mac's credentials that the library does not have.
    package internal(set) var joining = 0
    /// The credentials that both have.
    package internal(set) var same = 0
    package internal(set) var renamed: [Rename] = []
    package internal(set) var differing: [Difference] = []
    /// In use here, and in the library's Recycle Bin or deleted there, also if only an undecided change of another Mac says
    /// so: they move to the one of this Mac.
    package internal(set) var recycledHere: [String] = []
    /// In the Recycle Bin here, and in use in the library: they come back.
    package internal(set) var restoredHere: [String] = []
    /// They join, but stay on this Mac until the person has changed them.
    package internal(set) var notSynced: [NotSynced] = []
    /// What the library has not decided yet.
    package internal(set) var openConflicts = 0
    package internal(set) var removedMacChanges = 0
    package internal(set) var newerRecords = 0
    /// The undecided conflicts, holds and collisions of an earlier library that end here (`syncDecisionsEnding`).
    package internal(set) var decisionsEnding = 0

    package let binding: Data
    package let digests: SyncMergeDigests

    /// A credential here that becomes the library's `item`.
    struct Link: Sendable {
        let credentialID: String
        let item: SyncID
        /// The library's name for it.
        let name: String
        /// The permission that the person chose here, whatever an earlier membership made of it.
        let permission: CredentialPermission
    }

    /// A credential here that gets an item of its own.
    struct Addition: Sendable {
        let credentialID: String
        /// Nil when it keeps its name.
        let name: String?
        /// It is in use here, and moves to the Recycle Bin.
        let isRecycled: Bool
    }

    /// A record of the library that this commit applies as Receiving does, and what may come of it.
    struct Arrival: Sendable {
        let item: SyncID
        let outcomes: [SyncApplyOutcome]
    }

    var links: [Link] = []
    var additions: [Addition] = []
    /// The rows that go for the library's identical ones.
    var givenUp: [String] = []
    /// Groups, credentials and deletions, branches, cleanups, each by ascending record name.
    var arrivals: [Arrival] = []
    /// The groups that the library has, by normalized name.
    var libraryGroups: Set<String> = []

    init(binding: Data, digests: SyncMergeDigests) {
        self.binding = binding
        self.digests = digests
    }

    package static func == (one: Self, other: Self) -> Bool { one.digests == other.digests }

    package var description: String {
        "SyncMergePlan(addedHere: \(addedHere), joining: \(joining), same: \(same), renamed: \(renamed.count), "
            + "differing: \(differing.count), recycledHere: \(recycledHere.count), restoredHere: \(restoredHere.count), "
            + "notSynced: \(notSynced.count))"
    }

    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: ["summary": description], displayStyle: .struct) }
}

package enum SyncMergeCopy {
    /// Canonical (English) reason for the system authentication behind a merge.
    package static let reason = "merge this Mac's credentials"
}

extension Vault {
    /// What a merge with this library would do. It changes no credential and binds nothing. Only the digests of what it was
    /// made of are stored, so that a later launch can tell whether a plan made then is the one the person saw.
    package func planSyncMerge(_ inventory: SyncMergeInventory) throws -> SyncMergePlan {
        let key = try requireKey(), store = try store
        return try store.writeSyncTables { tables in
            try tables.requireMergeable(inventory)
            var planner = SyncMergePlanner(store: store, tables: tables, key: key, inventory: inventory)
            let plan = try planner.plan()
            try tables.setState(.pendingPlan, plan.digests.encoded())
            return plan
        }
    }

    /// The digests of the plan made last under this binding; nil before the first, and after the merge.
    package func syncMergeDigests() throws -> SyncMergeDigests? {
        try store.readSyncTables { try $0.state(.pendingPlan) }
            .flatMap { try? PropertyListDecoder().decode(SyncMergeDigests.self, from: $0) }
    }

    /// The consent behind a merge: the management session and fresh system authentication. Returns the session, which must
    /// still be open when the merge is committed.
    package func authorizeSyncMerge(using authenticator: ManagementAuthenticator) throws -> UInt64 {
        try authorizeSyncSession(using: authenticator, reason: SyncMergeCopy.reason)
    }
}

extension SyncTables {
    /// Only the binding that the inventory was made under, while this Mac's Add is on the chain, nothing freezes it, and its
    /// enrollment waits to merge: a cancel that was first wins.
    func requireMergeable(_ inventory: SyncMergeInventory) throws {
        guard let binding = try binding(), binding.id == inventory.binding, binding.libraryID == inventory.libraryID.rawValue,
              binding.state == .joining, binding.admission != nil, binding.freeze == nil,
              try ifReadable({ try enrollment() })??.state == .pendingMerge else { throw SyncMergeError.refused }
    }

    /// The local digest: every credential's ID and authentication tag, the permission that a link takes for it, and the
    /// stored groups. No payload is read. The permissions come from the earlier membership's records, which the commit clears.
    /// How many decisions end is not in it: while this Mac joins they only become fewer, and that asks for no other consent.
    func mergeLocalState(vaultKey: SymmetricKey) throws -> (digest: Data, permissions: [String: CredentialPermission]) {
        var hasher = SHA256(), permissions: [String: CredentialPermission] = [:]
        func add(_ data: Data) {
            withUnsafeBytes(of: UInt64(data.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
        }
        add(SyncLabel.v1("merge local"))
        let rows = try Row.fetchAll(db, sql: #"SELECT "id", "permission", "authentication_tag" FROM "credentials" ORDER BY "id""#)
        for row in rows {
            let id: String = row[0], stored: String = row[1]
            guard let tag = row[2] as Data? else { throw CredentialRecordAuthenticationError.missingAuthentication }
            // The base is the person's: a freeze, a withdrawal and a conflict cap only the row.
            let chosen = try autoreleasepool {
                try ifReadable { try boundRecord(credentialID: id)?.permission() }?.map { $0.hasHideIntent ? .hidden : $0.base }
            }
            guard let permission = chosen ?? CredentialPermission(rawValue: stored) else {
                throw VaultError.databaseError("Credential has an unknown permission.")
            }
            permissions[id] = permission
            for part in [Data(id.utf8), tag, Data(permission.rawValue.utf8)] { add(part) }
        }
        for group in try CredentialGroupsConfig.read(db, vaultKey: vaultKey).sorted() { add(Data(group.utf8)) }
        return (Data(hasher.finalize()), permissions)
    }
}
