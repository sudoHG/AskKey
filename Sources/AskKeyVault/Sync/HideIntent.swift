import AskKeyDevices
import Foundation

/// The Hide intent (credential-sync spec → Permissions → Explicit Hide). A local Hide
/// records it apart from the base, the reasons and any selected content, and the row
/// stays Hidden while it is outstanding: a remote version, Keep the Other's or turning
/// Use Allow from other Macs on may change the base, but not the row. It ends when the
/// person unhides here (`SyncPermissionState.choose`) or when it is fulfilled.
extension SyncPermissionState {
    /// The permission a version this Mac publishes carries: a resolution, Keep, Keep the
    /// Other's, Discard or any other version carries Hidden while the intent is outstanding.
    package func publishing(_ permission: CredentialPermission) -> CredentialPermission {
        hasHideIntent ? .hidden : permission
    }

    /// What the permission of either side of a decision comes from, for the decision's token: a Hide can change that
    /// without a change to send.
    var shownMark: Data { Data([UInt8(base.strictness), UInt8(synced.strictness), hasHideIntent ? 1 : 0]) }

    /// Fulfils the intent once a confirmed version carrying Hidden is the item's current
    /// version with no conflict, hold or collision open. That version is now the applied
    /// one, so the synced permission and the base become Hidden and the row stays Hidden.
    /// Returns false, and changes nothing, before then.
    @discardableResult
    package mutating func fulfillHideIntent(confirmedCurrent: CredentialPermission) -> Bool {
        guard hasHideIntent, confirmedCurrent == .hidden, !hasOpenDecision else { return false }
        synced = .hidden
        base = .hidden
        clearHideIntent()
        return true
    }
}

extension SyncTables {
    /// Fulfils the Hide intent of the credential bound to `itemID` once the item's confirmed current version carries
    /// Hidden. Every site that closes a decision or records a change publishing nothing new fulfils through this one
    /// guard (#467 verification, Astra R1-1 = Fable R1-2, Fable R2-1, R2-2, R1-6): a cleanup and a hold a cleanup
    /// covers, once the applied version dominates the branch (`awaitResolution`); any other covered hold; a covered
    /// branch at a departure; Discard of a held cleanup; a local-only Keep the Other's; and both capture exits. It
    /// changes nothing while any of these holds:
    /// - a version built here awaits confirmation, or an intent is pending: what this Mac publishes next is not the
    ///   applied version;
    /// - a decision is open, mirrored in the state or stored on the item (a conflict, a branch, a collision, a hold);
    /// - a cleanup closed a branch before a version deciding it applied here (`SyncRecordPayload.awaitedResolution`);
    /// - a dominating version's restriction applied alone while a freeze holds its content, so the applied version is
    ///   not current.
    /// An applied version whose content no longer validates leaves the intent as it is.
    func fulfillHideIntentIfCurrent(_ itemID: SyncID) throws {
        guard let record = try itemRecord(itemID), let id = record.credentialID, record.payload.awaitedResolution == nil,
              var bound = try boundRecord(credentialID: id), var state = bound.payload.permission,
              state.hasHideIntent, state.restricted == nil,
              try builtVersion(itemID) == nil, try pendingIntent(itemID) == nil,
              // A row that does not read counts as an open decision, so it never aborts a person's Hide (#467 Fable R2-1).
              (try? hasOpenDecision(record)) == false, try scannedRows(.held).allSatisfy({ $0.opened != nil }),
              let applied = try? record.payload.applied?.version(),
              let current = try? Self.credential(of: applied),
              state.fulfillHideIntent(confirmedCurrent: current.permission) else { return }
        bound.payload.permission = state
        try save(bound)
    }
}
