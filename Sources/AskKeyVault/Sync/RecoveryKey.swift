import AskKeyDevices
import CryptoKit
import Foundation

/// A new recovery key, in memory only. Printing either half shows nothing.
package struct SyncNewRecoveryKey: Sendable {
    /// What the person writes down.
    package let text: BackupRecoveryKey
    /// What the statement that sets it is made with.
    package let key: SyncRecoveryKey
}

extension BackupRecoveryKey {
    /// The key that this one is for a library. A key that was just generated and one that was typed for a restore both
    /// come from here.
    package func syncKey(for libraryID: SyncID) throws -> SyncRecoveryKey {
        try secret.withUnsafeBytes { try SyncRecoveryKey(secret: Data($0), libraryID: libraryID) }
    }
}

/// The recovery key of the library this Mac is a member of (credential-sync spec → Recovery key, rotation and restore).
/// The Vault makes it and keeps no part of it. It keeps only which statements have set a key here that nobody has confirmed, or
/// one that a choice at a fork has brought: the *marker*.
extension Vault {
    /// Needs the management session. Nothing is stored.
    package func makeSyncRecoveryKey() throws -> SyncNewRecoveryKey {
        try requireManagementSession()
        _ = try requireKey()
        guard let libraryID = try store.readSyncTables({ try $0.boundLibraryID() }) else { throw SyncStorageError.bindingEnded }
        let text = BackupRecoveryKey.generate()
        return SyncNewRecoveryKey(text: text, key: try text.syncKey(for: libraryID))
    }

    /// Keeps the management session open while a person reads or types a key that is shown once. One that has ended stays so.
    package func renewManagementSession() throws { try requireManagementSession() }

    /// The person has the key that `statement` set. An earlier one that nobody has confirmed stays unsaved: a choice at a fork
    /// may bring it back. It asks for no permit, because they may confirm it whatever has become of the account meanwhile,
    /// but it holds the gate's lock, as every write of a pass does, so that the library is not reopened over it.
    package func confirmSyncRecoveryKey(_ statement: SyncDigest, binding: Data) throws {
        try requireManagementSession()
        try deviceState.withLock {
            try writeSync(binding) { tables, _ in
                // A row that does not open goes, or no confirmation would end what it says of every key.
                try tables.setDigests(.pendingRecoveryKey, tables.unsavedRecoveryKeys()?.subtracting([statement]) ?? [])
            }
        }
    }

    /// **Later**: the founder is not offered a recovery key any more (`SyncBindingPayload.offersRecoveryKey`), and can still
    /// create one. A key on the chain ends the offer by itself.
    package func endSyncRecoveryKeyOffer() throws {
        try deviceState.withLock { try store.writeSyncTables { try $0.endRecoveryKeyOffer() } }
    }
}

extension SyncTables {
    /// The statements with which this Mac has set a key that nobody has confirmed, on the chain or not, and those whose key a
    /// choice has brought (`SyncChainUpdate.broughtRecoveryKey`). Nil when the row does not open: then any may be among them.
    func unsavedRecoveryKeys() throws -> Set<SyncDigest>? {
        try ifReadable { try digests(.pendingRecoveryKey) }
    }

    /// Joins the transaction that stores the append, so that no statement is sent without it, or the one of the choice. An
    /// append that is dropped does not take it out: a request that CloudKit still had may arrive late.
    func noteUnsavedRecoveryKey(_ statement: SyncDigest) throws {
        try setDigests(.pendingRecoveryKey, (unsavedRecoveryKeys() ?? []).union([statement]))
    }

    func endRecoveryKeyOffer() throws {
        guard var binding = try binding(), binding.offersRecoveryKey == true else { return }
        binding.offersRecoveryKey = nil
        try setState(.binding, binding.encoded())
    }

    /// A row that holds nothing but digests.
    func digests(_ key: SyncStateKey) throws -> Set<SyncDigest> {
        guard let stored = try state(key) else { return [] }
        guard let digests = try? PropertyListDecoder().decode([Data].self, from: stored) else {
            throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
        }
        return Set(digests.compactMap(SyncDigest.init(rawValue:)))
    }

    func setDigests(_ key: SyncStateKey, _ digests: Set<SyncDigest>) throws {
        guard !digests.isEmpty else { return try deleteState(key) }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try setState(key, encoder.encode(digests.sorted().map(\.rawValue)))
    }
}
