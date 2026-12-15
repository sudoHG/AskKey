import Foundation
import GRDB

extension VaultStore {
    /// The rules for a local change to a credential bound to an item (credential-sync
    /// spec → Permissions → Under a reason and Explicit Hide), run inside the row write's
    /// transaction by every local writer: the management writes `performCredentialMutation`
    /// and the Recycle Bin make, group deletion, and agent writes. A credential bound to
    /// no item, or a library before 0004, is changed exactly as before.
    ///
    /// - A change of permission, or a Hide, is a local permission change: it sets the
    ///   base, a Hide also records the Hide intent, and an unhide clears it. Any other
    ///   write that keeps the row's permission keeps the base, so saving an editor during
    ///   a freeze does not turn an Allow base into the Ask every time the row shows.
    /// - While a hold, a published conflict or a collision is open, only a Hide that
    ///   changes nothing else is taken; every other change throws `refusal`. During a
    ///   local-only conflict, edits to this Mac's revision are taken and keep the reason.
    /// - The proposed row gets the effective permission, so it never holds a base that a
    ///   stricter reason caps.
    func applyLocalSyncChange(_ db: Database, current: CredentialRecord, proposed: inout CredentialRecord,
                              refusal: VaultError = .credentialSyncDecisionPending) throws {
        guard let tables = try syncTables(in: db),
              var record = try tables.boundRecord(credentialID: current.id) else { return }
        var state = try record.permission()
        guard let chosen = CredentialPermission(rawValue: proposed.permission) else {
            throw VaultError.databaseError("Credential has an unknown permission.")
        }
        // A Hide is a write of Hidden that changes nothing else, such as the
        // inspector's; it records the intent even on a row a cap already hides.
        let isHide = try chosen == .hidden && proposed.differsOnlyInPermission(from: current)
        if state.localChangeLimit == .choicesAndHide, !isHide { throw refusal }
        if isHide || proposed.permission != current.permission { state.choose(chosen) }
        proposed.permission = state.effective.rawValue
        record.payload.permission = state
        try tables.save(record)
    }

    /// A permanent deletion is refused while a hold, a published conflict or a collision
    /// is open, as every change other than Hide is.
    func requireLocalSyncRemoval(_ db: Database, credentialID: String,
                                 refusal: VaultError = .credentialSyncDecisionPending) throws {
        guard let tables = try syncTables(in: db),
              let record = try tables.boundRecord(credentialID: credentialID) else { return }
        guard try record.permission().localChangeLimit != .choicesAndHide else { throw refusal }
    }
}

extension CredentialRecord {
    /// Whether every stored field other than the permission and the updated time is
    /// unchanged: re-encrypting a field, even with the same plaintext, counts as a change.
    func differsOnlyInPermission(from other: CredentialRecord) throws -> Bool {
        func normalized(_ record: CredentialRecord) throws -> Data {
            var record = record
            record.permission = ""
            record.updatedAt = ""
            record.authenticationTag = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(record)
        }
        return try normalized(self) == normalized(other)
    }
}
