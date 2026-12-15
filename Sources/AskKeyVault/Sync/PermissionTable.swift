import Foundation

/// What applies and what is published, by Use Allow from other Macs (credential-sync
/// spec → Permissions, the table). A local change sets the base to the chosen
/// permission in either mode (`SyncPermissionState.choose`); this table says what it
/// publishes. With the setting off, this Mac's own Allow never reaches another Mac.
package enum SyncPermissionTable {
    /// A local change that may publish a version.
    package enum LocalChange: Equatable, Sendable {
        /// A credential created here, with its chosen permission.
        case create(CredentialPermission)
        case hide
        /// An unhide here, to the chosen Allow or Ask every time.
        case unhide(CredentialPermission)
        /// Allow ↔ Ask every time, to the chosen permission.
        case toggle(CredentialPermission)
        case contentEdit
        case keepThisMacs
    }

    /// How a credential is bound to an item on a new binding.
    package enum Binding: Equatable, Sendable {
        /// Founding, Start Over, or a credential only this Mac brings to a merge: it is
        /// published as a local create of the row's permission.
        case local
        /// A merge link to the library's copy, which carries `remote`.
        case link(remote: CredentialPermission)
        /// A credential only the library has at a merge: applied as a remote version.
        case arrival(remote: CredentialPermission)
        /// A restore from iCloud, of a version carrying `remote`.
        case restore(remote: CredentialPermission)
    }

    /// The base when a remote version applies, or on Keep or Keep the Other's: its
    /// permission with the setting on; otherwise Hidden if it is Hidden, else Ask every time.
    package static func appliedBase(_ permission: CredentialPermission, allowRemote: Bool) -> CredentialPermission {
        if allowRemote { return permission }
        return permission == .hidden ? .hidden : .ask
    }

    /// What a local change publishes, or nil when it publishes nothing. `state` is the
    /// credential's state after the change (nil for a create), and `outbound` the
    /// permission a pending intent already publishes. An outstanding Hide intent makes
    /// every published permission Hidden.
    package static func published(_ change: LocalChange, allowRemote: Bool, state: SyncPermissionState?,
                                  outbound: CredentialPermission?) -> CredentialPermission? {
        let permission: CredentialPermission?
        switch change {
        case .create(let chosen):
            permission = allowRemote || chosen == .hidden ? chosen : .ask
        case .hide:
            permission = .hidden
        case .unhide(let chosen):
            permission = allowRemote ? chosen : .ask
        case .toggle(let chosen):
            permission = allowRemote ? chosen : nil
        case .contentEdit, .keepThisMacs:
            guard let state else { return nil }
            permission = allowRemote ? state.base : outbound ?? state.synced
        }
        guard let permission else { return nil }
        return state?.publishing(permission) ?? permission
    }

    /// A credential's state on a new binding, from `own`, the permission its row holds.
    /// `synced` is what the binding publishes or applies.
    package static func initial(_ binding: Binding, own: CredentialPermission,
                                allowRemote: Bool) -> SyncPermissionState {
        switch binding {
        case .local:
            let published = published(.create(own), allowRemote: allowRemote, state: nil, outbound: nil) ?? .ask
            return SyncPermissionState(base: own, synced: published)
        case .link(let remote):
            let stricter = CredentialPermission.strictest(own, [remote])
            let base = allowRemote ? stricter : (own == .hidden || remote == .hidden ? .hidden : own)
            return SyncPermissionState(base: base, synced: stricter)
        case .arrival(let remote):
            return SyncPermissionState(base: appliedBase(remote, allowRemote: allowRemote), synced: remote)
        case .restore(let remote):
            let restored: CredentialPermission = remote == .hidden ? .hidden : .ask
            return SyncPermissionState(base: restored, synced: restored)
        }
    }
}
