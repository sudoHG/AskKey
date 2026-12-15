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

    /// Whether this Mac must publish Hidden over a version that applied without it.
    package func needsHiddenPublished(over applied: CredentialPermission) -> Bool {
        hasHideIntent && applied != .hidden
    }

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
