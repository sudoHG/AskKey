import AskKeyDevices
import Foundation
import GRDB

/// Why this Mac holds content back in both directions (credential-sync spec → Freeze and branch choice). When several
/// stand, the first in this order is kept.
package enum SyncFreezeReason: String, Codable, Sendable {
    /// The chain has a fork that nobody has decided on this Mac. Only a choice ends it.
    case fork
    /// The last head of a member has another statement at a position this Mac has.
    case differs
    /// The last head of a member is at a position that a complete fetch did not reach: this Mac may have been removed,
    /// or changes are being held back.
    case ahead
    /// The same, for a head that this Mac cannot open because its record names an epoch beyond this Mac's.
    case unopened
}

/// The `binding` row of `sync_state` (credential-sync spec → Local storage): the library this Mac
/// syncs with, or synced with last. Every field after `libraryID` is optional, so a payload that an
/// earlier task stored still reads.
package struct SyncBindingPayload: Codable, Equatable, Sendable {
    package enum State: String, Codable, Sendable {
        /// Founding, or waiting to merge: the chain is followed, and no credential is bound yet.
        case joining
        case member
        /// Ended by this Mac's own Leave, by a Remove, or by an identity reset.
        case left, removed, reset
    }

    package let libraryID: Data
    /// Nil in the first payload, which only a member stored.
    package internal(set) var state: State?
    /// Random for each binding, so that work begun under one never counts for the next, even when
    /// the Mac joins the same library again.
    package internal(set) var id: Data?
    package internal(set) var userRecordName: String?
    /// This Mac's own admission, once its Found or Add is on the chain.
    package internal(set) var admission: Data?
    /// The statement this Mac followed last.
    package internal(set) var following: Data?
    /// The chain's tip when the departures on it were last applied to what this Mac holds. While it is another
    /// statement than `following`, a departure may still have to be, also after a crash between the two commits.
    package internal(set) var departuresSettled: Data?
    /// Nil while content flows. `Vault.setSyncFreeze` alone changes it, together with the bound rows.
    package internal(set) var freeze: SyncFreezeReason?
    /// The bound rows carry the `freeze` reason, so a row bound from now on takes it too. False while Use Allow from
    /// other Macs reads off.
    package internal(set) var freezeCapsRows: Bool?
    /// The statements the person chose at forks, each the child that this Mac's path continues on.
    package internal(set) var chosen: [Data]?

    package init(libraryID: SyncID) {
        self.libraryID = libraryID.rawValue
    }

    package init(encoded: Data) throws {
        self = try PropertyListDecoder().decode(Self.self, from: encoded)
    }

    package func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    package var isMember: Bool { state == nil || state == .member }
    package var hasEnded: Bool { !isMember && state != .joining }

    /// No pass judges the freeze of a binding that has ended, so nothing may act on it any more, as a change of Use Allow
    /// from other Macs would. The bound rows keep their `freeze` reason until the person chooses a permission.
    mutating func end(as state: State) {
        (self.state, freeze, freezeCapsRows) = (state, nil, nil)
    }
}

package enum SyncChoiceCopy {
    /// Canonical (English) reason for the system authentication behind a choice at a fork.
    package static let reason = "choose the Mac list"
}

extension Vault {
    /// The consent behind a choice at a fork (credential-sync spec → Freeze and branch choice): the management session
    /// and fresh system authentication. Returns the session, which must still be open when the choice is stored.
    package func authorizeSyncChoice(using authenticator: ManagementAuthenticator) throws -> UInt64 {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncChoiceCopy.reason)
        _ = try requireKey()
        guard let session = managementSessionID else { throw VaultError.managementAuthenticationRequired }
        return session
    }
}

extension VaultStore {
    /// Makes this Mac a member in the caller's transaction, the one that binds the library's
    /// credentials, so every local change from that commit on records its intent. A binding to this
    /// library that stands is kept, and one that was joining becomes a member's. One to another
    /// library, one that has ended, or one this reader cannot read is refused.
    func storeSyncBinding(_ db: Database, libraryID: SyncID) throws {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        var binding = SyncBindingPayload(libraryID: libraryID)
        if let stored = try tables.state(.binding) {
            guard let current = try? SyncBindingPayload(encoded: stored), current.libraryID == libraryID.rawValue,
                  !current.hasEnded else { throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue) }
            if current.isMember { return }
            binding = current
            binding.state = .member
        }
        try tables.setState(.binding, binding.encoded())
    }
}

extension SyncTables {
    /// Whether this Mac is a member of a library: only then does a local change record an intent. A
    /// binding this reader cannot read counts, so that no change goes unrecorded.
    func isBound() throws -> Bool {
        guard let stored = try state(.binding) else { return false }
        return (try? SyncBindingPayload(encoded: stored))?.isMember ?? true
    }

    /// The library this Mac is a member of; nil when there is none, or when the payload is not one
    /// this reader knows, which leaves Use Allow from other Macs reading off.
    package func boundLibraryID() throws -> SyncID? {
        guard let binding = try binding(), binding.isMember else { return nil }
        return SyncID(rawValue: binding.libraryID)
    }

    func binding() throws -> SyncBindingPayload? {
        try state(.binding).flatMap { try? SyncBindingPayload(encoded: $0) }
    }

    /// Whether a credential bound to an item now takes the `freeze` reason. The stored state says so, because there may be
    /// no other bound row to ask.
    func freezesNewRows() throws -> Bool {
        guard let binding = try binding(), binding.isMember else { return false }
        return binding.freeze != nil && binding.freezeCapsRows == true
    }

    /// The freeze as the bound rows have it from this transaction on. Without a binding there is nothing to keep it in.
    func saveFreeze(_ reason: SyncFreezeReason?, capsRows: Bool) throws {
        guard var binding = try binding() else { return }
        (binding.freeze, binding.freezeCapsRows) = (reason, reason == nil ? nil : capsRows)
        try setState(.binding, binding.encoded())
    }

    /// The binding `id` names, or `bindingEnded` once it has ended or another one replaced it.
    func liveBinding(_ id: Data) throws -> SyncBindingPayload {
        guard let binding = try binding(), binding.id == id, !binding.hasEnded else { throw SyncStorageError.bindingEnded }
        return binding
    }

    /// Ends the binding, if there is one, as an identity reset does. One this reader cannot read goes.
    func endBinding(_ state: SyncBindingPayload.State) throws {
        guard var binding = try binding() else { return try deleteState(.binding) }
        guard !binding.hasEnded else { return }
        binding.end(as: state)
        try setState(.binding, binding.encoded())
    }
}

extension Vault {
    package func syncBinding() throws -> SyncBindingPayload? {
        try store.readSyncTables { try $0.binding() }
    }

    /// The same for whoever decides whether sync may run: nil means that no row says anything about a library. A payload
    /// that this reader does not know is refused, as a row that does not open is.
    package func requireReadableSyncBinding() throws -> SyncBindingPayload? {
        try store.readSyncTables { tables in
            guard let stored = try tables.state(.binding) else { return nil }
            guard let binding = try? SyncBindingPayload(encoded: stored) else {
                throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
            }
            return binding
        }
    }

    /// Whether the binding `id` names still stands: a permit's `verifyStorage`.
    package func isSyncBindingLive(_ id: Data) throws -> Bool {
        try store.readSyncTables { (try? $0.liveBinding(id)) != nil }
    }

    /// Starts a binding for founding or joining a library, while no other stands. What the chain, the
    /// transport and the inbound queue held for an earlier one goes. The item mapping stays, and so do the
    /// earlier library's unsent versions and intents in `sync_outbound`, which are not for this one.
    package func beginSyncBinding(libraryID: SyncID, userRecordName: String) throws -> SyncBindingPayload {
        try requireManagementSession()
        return try store.writeSyncTables { tables in
            if let stored = try tables.state(.binding), (try? SyncBindingPayload(encoded: stored))?.hasEnded != true {
                throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
            }
            for table in [SyncTable.chain, .envelopes, .heads, .inbound] { try tables.delete(table) }
            for key in [SyncStateKey.transport, .failing, .lastSync] { try tables.deleteState(key) }
            try tables.deleteAppend()
            var binding = SyncBindingPayload(libraryID: libraryID)
            (binding.state, binding.id, binding.userRecordName) = (.joining, SyncID.random().rawValue, userRecordName)
            try tables.setState(.binding, binding.encoded())
            return binding
        }
    }
}
