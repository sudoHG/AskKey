import AskKeyDevices
import Foundation
import GRDB

/// A credential to bind to an item on a new binding.
package struct SyncPermissionBinding: Equatable, Sendable {
    package let credentialID: String
    package let itemID: SyncID
    package let binding: SyncPermissionTable.Binding

    package init(credentialID: String, itemID: SyncID, binding: SyncPermissionTable.Binding) {
        self.credentialID = credentialID
        self.itemID = itemID
        self.binding = binding
    }
}

package enum SyncPermissionCopy {
    /// The system authentication reason for turning Use Allow from other Macs on.
    package static let turnOnReason = "use Allow from other Macs"
}

/// Permission changes that sync makes (credential-sync spec → Permissions). Each runs
/// under the access gate's exclusive change, recomputes the rows it touches in one
/// transaction, revalidates every credential whose permission it lowered and notifies
/// once. Remote and automatic changes use the background change, which never lifts or
/// reports a pause; changes the person makes use the management change.
extension Vault {
    /// The permission state of the credential bound to an item, or nil when none is.
    package func syncPermissionState(credentialID: String) throws -> SyncPermissionState? {
        try store.readSyncTables { try $0.boundRecord(credentialID: credentialID)?.permission() }
    }

    /// Opens `reason` on each credential, or replaces the cap of the open reason with
    /// its kind and source. Every credential must be bound to an item; a mapping kept
    /// after its credential was deleted permanently has no row to restrict and is skipped,
    /// so it never aborts the rest of the batch.
    @discardableResult
    package func addSyncRestriction(_ reason: SyncRestrictionReason,
                                    credentialIDs: [String]) throws -> [SyncPermissionChange] {
        try changeSyncPermissions(gate: .background) { store, changes in
            changes = try store.db.write { db in
                try credentialIDs.compactMap { id in
                    if let change = try store.updateSyncPermission(db, credentialID: id, { $0.add(reason) }) {
                        return change
                    }
                    guard try store.syncTables(in: db)?.boundRecord(credentialID: id) != nil else {
                        throw VaultError.credentialNotFound(id)
                    }
                    return nil
                }
            }
        }
    }

    /// Lifts the open reason with this kind and source from each credential; every
    /// other reason stays. A credential no longer bound to an item keeps its row.
    @discardableResult
    package func removeSyncRestriction(_ kind: SyncRestrictionReason.Kind, source: Data,
                                       credentialIDs: [String]) throws -> [SyncPermissionChange] {
        try changeSyncPermissions(gate: .background) { store, changes in
            changes = try store.db.write { db in
                try credentialIDs.compactMap { id in
                    try store.updateSyncPermission(db, credentialID: id) { $0.remove(kind, source: source) }
                }
            }
        }
    }

    /// Freezes this Mac for `reason`, or thaws it: the binding keeps the reason, and every bound row takes or loses the
    /// `freeze` reason, in one transaction. While frozen, each has it unless Use Allow from other Macs reads exactly off:
    /// a value that cannot be read keeps the stricter state here, as reading it as off does for applies. A row bound
    /// later asks the binding (`freezesNewRows`), so the same freeze again, which every pass of a frozen Mac asks for,
    /// writes nothing.
    @discardableResult
    package func setSyncFreeze(_ reason: SyncFreezeReason?, under permit: SyncPermit) throws -> [SyncPermissionChange] {
        try changeSyncPermissions(gate: .background) { store, changes in
            // Inside the exclusive change, which a change of the setting takes too, and before the transaction: the read
            // takes the device lock. The permit is checked in here as well (`syncStepResult`).
            let capsRows = reason != nil && (try? syncAllowRemote(libraryID: permit.libraryID)) != .off
            changes = try permit.checked {
                try store.db.write { db in
                    let tables = try store.syncTables(in: db)
                    if let binding = try tables?.binding(), binding.freeze == reason, binding.freezeCapsRows ?? false == capsRows {
                        return []
                    }
                    try tables?.saveFreeze(reason, capsRows: capsRows)
                    return try store.updateAllSyncPermissions(db) { state in
                        if reason == nil { state.removeAll(.freeze) } else if capsRows { state.add(.freeze) }
                    }
                }
            }
        }
    }

    /// Turns Use Allow from other Macs on, which can widen access: it needs the
    /// management session and fresh system authentication. The Keychain value is written
    /// before the commit that relies on it, so a failed commit leaves the old bases. Each
    /// base becomes its applied version's synced permission, and every bound row gets
    /// the `freeze` reason while the binding says that this Mac is frozen. That is read in
    /// the same transaction, since a freeze may begin or end while the person authenticates.
    @discardableResult
    package func turnOnSyncAllowRemote(libraryID: SyncID, using authenticator: ManagementAuthenticator) throws -> [SyncPermissionChange] {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncPermissionCopy.turnOnReason)
        _ = try requireKey()
        try saveSyncAllowRemote(true, libraryID: libraryID)
        return try changeSyncPermissions(gate: .management) { store, changes in
            changes = try store.db.write { db in
                let tables = try store.syncTables(in: db), reason = try tables?.binding()?.freeze
                if let reason { try tables?.saveFreeze(reason, capsRows: true) }
                return try store.updateAllSyncPermissions(db) { state in
                    state.adoptSyncedPermission()
                    if reason != nil { state.add(.freeze) }
                }
            }
        }
    }

    /// Turns Use Allow from other Macs off, in the management session without fresh
    /// authentication. Bases stay, so the Mac keeps its current permissions, except
    /// that while frozen every Allow base first becomes Ask every time. The `freeze`
    /// reasons are lifted only after the Keychain value reads off, so an interruption
    /// at any step leaves a state at least as strict.
    @discardableResult
    package func turnOffSyncAllowRemote(libraryID: SyncID) throws -> [SyncPermissionChange] {
        try requireManagementSession()
        _ = try requireKey()
        return try changeSyncPermissions(gate: .management) { store, changes in
            changes = try store.db.write { db in
                let isFrozen = try store.syncTables(in: db)?.binding()?.freeze != nil
                return try store.updateAllSyncPermissions(db) { state in
                    if isFrozen || state.contains(.freeze) { state.keepFrozenPermission() }
                }
            }
            try saveSyncAllowRemote(false, libraryID: libraryID)
            changes += try store.db.write { db in
                let tables = try store.syncTables(in: db)
                if let reason = try tables?.binding()?.freeze { try tables?.saveFreeze(reason, capsRows: false) }
                return try store.updateAllSyncPermissions(db) { $0.removeAll(.freeze) }
            }
        }
    }

    /// Initialization on every binding (founding, merge, Start Over, a restore's
    /// founding): writes Use Allow from other Macs for the new library first, on unless
    /// the person turned it off in that authenticated flow, then, in one transaction,
    /// stores the library binding, binds each credential with the base and synced
    /// permission the table gives its row's permission, and gives every stored group an
    /// item created here. From that commit on, every local change records its intent. A
    /// failure after the Keychain write binds nothing.
    @discardableResult
    package func initializeSyncPermissions(libraryID: SyncID, allowRemote: Bool,
                                           bindings: [SyncPermissionBinding]) throws -> [SyncPermissionChange] {
        try initializeSyncPermissions(libraryID: libraryID, allowRemote: allowRemote) { _ in bindings }
    }

    /// The same for the founding that began the binding `id`, once its Found is on the chain: with the answer that the
    /// founding kept, and for every credential, recycled ones included. They are listed in the transaction that makes this
    /// Mac a member, because nothing else would ever send one that an agent creates after the list and before that commit.
    @discardableResult
    package func finishSyncFounding(_ id: Data) throws -> [SyncPermissionChange] {
        guard let founding = try unfinishedSyncFounding(), founding.binding == id else { throw SyncStorageError.bindingEnded }
        return try initializeSyncPermissions(libraryID: founding.libraryID,
                                             allowRemote: syncAllowRemote(libraryID: founding.libraryID).isOn) { tables in
            let binding = try tables.liveBinding(id)
            guard binding.state == .joining, binding.admission != nil else { throw SyncStorageError.bindingEnded }
            return try String.fetchAll(tables.db, sql: #"SELECT "id" FROM "credentials" ORDER BY "id""#).map { id in
                // An earlier library's mapping stands, so its item does too.
                let itemID = try tables.boundRecord(credentialID: id)?.itemID ?? .random()
                return .init(credentialID: id, itemID: itemID, binding: .local)
            }
        }
    }

    /// `list` runs in the transaction that stores the binding, before it does.
    private func initializeSyncPermissions(libraryID: SyncID, allowRemote: Bool,
                                           _ list: (SyncTables) throws -> [SyncPermissionBinding]) throws -> [SyncPermissionChange] {
        try requireManagementSession()
        let key = try requireKey()
        try saveSyncAllowRemote(allowRemote, libraryID: libraryID)
        return try changeSyncPermissions(gate: .management) { store, changes in
            changes = try store.db.write { db in
                guard let tables = try store.syncTables(in: db) else { throw SyncStorageError.unavailable }
                let bindings = try list(tables)
                try store.storeSyncBinding(db, libraryID: libraryID)
                let bound = try bindings.map {
                    try store.bindSyncPermission(db, credentialID: $0.credentialID, itemID: $0.itemID,
                                                 binding: $0.binding, allowRemote: allowRemote)
                }
                for name in try CredentialGroupsConfig.read(db, vaultKey: key).sorted() {
                    try store.captureSyncGroupCreation(db, name: name)
                }
                return bound
            }
        }
    }

    /// Runs `body` under the exclusive change of `gate`. Every change it records,
    /// including those of a transaction that committed before a later step failed, is
    /// revalidated as a local management change is when it lowered the permission:
    /// pending requests and approvals end and delivered files are revoked.
    private func changeSyncPermissions(gate: AgentAccessGate.ChangeKind,
                                       _ body: (VaultStore, inout [SyncPermissionChange]) throws -> Void) throws
        -> [SyncPermissionChange] {
        let deliveryManager = try fileDeliveryManager.get()
        let store = try store
        let wasPaused = try agentAccessGate.beginExclusiveChange(gate)
        var changes: [SyncPermissionChange] = []
        defer {
            for change in changes where change.lowered {
                brokerRequests.cancelPending(credentialID: change.credentialID)
                approvalRequests.cancelPending(credentialID: change.credentialID)
                deliveryManager.revoke(credentialID: change.credentialID)
            }
            finishCredentialChange(wasPaused: wasPaused, snapshotChanged: changes.contains(where: \.changed))
        }
        try body(store, &changes)
        return changes
    }
}
