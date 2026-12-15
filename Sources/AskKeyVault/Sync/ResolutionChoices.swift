import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// Why a resolution was refused before anything was written.
package enum SyncResolutionError: Error, Equatable, Sendable {
    /// No such conflict or collision is open.
    case notOpen
    /// The conflict changed since it was shown: a side, or this Mac's unsent change. Show it again.
    case changed
    /// This Mac's side is unsent: the next build, after a complete fetch, carries it onto a branch first.
    case notReady
    /// The conflict does not offer this choice.
    case choiceNotOffered
}

package enum SyncResolutionCopy {
    /// The system authentication reason for resolving, keeping or discarding.
    package static let resolveReason = "resolve a sync conflict"
}

/// The rows a choice writes, prepared outside the transaction: the other side's credential as this Mac stores
/// it, under its own name or, for Keep Both, the first free `<name> <suffix>`.
struct SyncResolutionRows {
    var other: CredentialRecord?
    var otherName: String?
    let allowRemote: Bool
    let now: Date
}

/// The person's choices for a conflict (credential-sync spec → Conflicts: Keep This Mac's, Keep the Other's,
/// Keep Both; Delete versus edit: Keep the Edit, Accept the Deletion). Each needs the management session and
/// fresh system authentication, and is written with its plan in one transaction under the management exclusive
/// change (`ResolutionApply.swift`); every credential it changes is revalidated as a local change is.
extension Vault {
    /// Resolves the conflict `source` names on the original item. `renameSuffix` gives Keep Both's suffix for a
    /// candidate number, as backup import takes it: for 1 "(from <Mac>)", then the numbered ones.
    package func resolveSyncConflict(_ conflict: SyncConflict, choice: SyncResolutionChoice,
                                     renameSuffix: (Int) -> String,
                                     using authenticator: ManagementAuthenticator) throws {
        let itemID = conflict.itemID, source = conflict.source
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncResolutionCopy.resolveReason)
        let key = try requireKey()
        let store = try store
        guard let sides = try store.readSyncTables({ try $0.conflictSides(itemID: itemID, source: source) }) else {
            throw SyncResolutionError.notOpen
        }
        guard sides.token == conflict.token else { throw SyncResolutionError.changed }
        guard sides.isReady else { throw SyncResolutionError.notReady }
        guard sides.conflict.choices.contains(choice) else { throw SyncResolutionError.choiceNotOffered }
        var rows = SyncResolutionRows(allowRemote: syncCapture().allowRemote, now: currentDate)
        if var theirs = sides.theirs, choice == .keepTheOthers || choice == .keepBoth || choice == .keepTheEdit {
            // Keep Both's copy, and Keep the Edit's new item when a credential here holds its name (the
            // original's recycled copy on a Mac that applied the deletion, Astra R1-11), take a free name.
            if try choice == .keepBoth || (choice == .keepTheEdit && isSyncNameTaken(theirs.name, key: key)) {
                theirs.name = try freeSyncName(for: theirs.name, renameSuffix: renameSuffix, key: key)
                rows.otherName = theirs.name
            }
            rows.other = try syncAppliedRecord(theirs, key: key)
        }
        try withSyncBackgroundChange(gate: .management) { store in
            try store.writeSyncTables { tables in
                guard let current = try tables.conflictSides(itemID: itemID, source: source) else {
                    throw SyncResolutionError.notOpen
                }
                guard current == sides else { throw SyncResolutionError.changed }
                return ((), try store.resolveSyncConflict(tables, sides, choice: choice, rows: rows))
            }
        }
    }

    /// Whether a credential here, recycled ones included, holds the name.
    func isSyncNameTaken(_ name: String, key: SymmetricKey) throws -> Bool {
        let store = try store
        let index = CredentialIndex.hash(normalizedName: CredentialName.normalized(name), vaultKey: key)
        return try store.db.read { try CredentialRecord.filter(Column("name_index") == index).fetchCount($0) > 0 }
    }

    /// The first `<name> <suffix>` no credential here holds, recycled ones included, numbered as backup import
    /// numbers its candidates.
    func freeSyncName(for name: String, renameSuffix: (Int) -> String, key: SymmetricKey) throws -> String {
        let store = try store
        return try store.db.read { db in
            let count = try CredentialRecord.fetchCount(db)
            for number in 1...(count + 2) {
                let candidate = try BackupImportPlanner.candidate(for: name, suffix: renameSuffix(number))
                let index = CredentialIndex.hash(normalizedName: CredentialName.normalized(candidate), vaultKey: key)
                if try CredentialRecord.filter(Column("name_index") == index).fetchCount(db) == 0 { return candidate }
            }
            throw VaultError.credentialNameConflict(name)
        }
    }
}

extension SyncPermissionState {
    /// What a version this Mac publishes for its own side carries (Local content edit; Keep This Mac's).
    func publishingOwn(_ own: CredentialPermission, allowRemote: Bool) -> CredentialPermission {
        SyncPermissionTable.published(.keepThisMacs, allowRemote: allowRemote, state: self, outbound: own) ?? own
    }
}
