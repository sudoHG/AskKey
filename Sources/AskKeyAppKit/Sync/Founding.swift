import AskKeyDevices
import AskKeyVault
import Foundation

/// A library to found, and this Mac as its founder: what the person consents to, and what the Found then says.
struct SyncFounding: Equatable, Sendable {
    let libraryID: SyncID
    let founder: SyncStatement.Member

    /// What the consent has to cover, alone or with the Add of the first other Mac.
    var operation: SyncApprovedOperation { .found(founder) }
}

/// Founding a library (credential-sync spec → State machines → Founding): an operation of its own, for the first Add, for
/// Start Over and for the restore. Each step leaves something to go on from, at once or after a relaunch:
///
/// 1. The person's answer to Use Allow from other Macs, in the Keychain, and the binding with the founder. Nothing was sent.
/// 2. The Found, stored and then sent. From the moment it is stored, CloudKit may have it, so it is never replaced.
/// 3. The Found on the chain here. The library exists.
/// 4. The credentials and groups bound, and with the same commit this Mac is a member.
///
/// Then the coordinator gets its schedule, and the credentials go like any other change, which needs nobody. Until then the
/// founding goes on only with the person there: the Found needs a consent and the fourth step the management session.
extension SyncServices {
    /// A library that nobody has, with this Mac's card. It is stored nowhere before the person has consented to it.
    func newFounding(named displayName: String) throws -> SyncFounding {
        guard let card else { throw DeviceIdentityError.unusable }
        return SyncFounding(libraryID: .random(), founder: .init(card: card, headID: .random(), displayName: displayName))
    }

    /// Founds it, while this Mac is in no library and no other founding or join stands. `grant` covers its `operation`.
    /// What stops it leaves the founding for `resumeFounding`.
    func found(_ founding: SyncFounding, allowRemote: Bool, approvedBy grant: SyncSignatureGrant) async throws {
        guard let accountName, vault.deviceAccess.isVerified(account: accountName) == true else { throw SyncUnavailable(state: state) }
        _ = try vault.beginSyncFounding(libraryID: founding.libraryID, as: founding.founder, allowRemote: allowRemote,
                                        userRecordName: accountName)
        try await resumeFounding { _ in grant }
    }

    /// Goes on with the founding that stands, from the step at which it stopped, in the management session. `consent` is
    /// asked only when the Found has to be sent, for exactly the founder that was stored. Returns once this Mac is a member.
    func resumeFounding(_ consent: @MainActor (SyncFounding) async throws -> SyncSignatureGrant) async throws {
        try await withCoordinator { coordinator in
            guard let stored = try vault.unfinishedSyncFounding() else { return }
            if try await !isFounded(stored, coordinator) {
                let founding = SyncFounding(libraryID: stored.libraryID, founder: stored.founder), grant = try await consent(founding)
                foundingGrants.append(grant)
                try await coordinator.found(founding.founder, approvedBy: grant)
            }
            do { try await Self.finish(stored.binding, in: vault) } catch SyncStorageError.bindingEnded {
                // Unless another call has finished it.
                guard try vault.syncBinding()?.isMember == true else { throw SyncStorageError.bindingEnded }
            }
        }
        foundingGrants = []
    }

    /// The person gives the founding up. False if the library stays: CloudKit has it, with this Mac alone, and the founding
    /// is offered again. Once a Found is stored, CloudKit may have it, so only a complete read lets go of it. Without one
    /// this throws, and the founding stays as it is.
    func endFounding() async throws -> Bool {
        for grant in foundingGrants { grant.end() }
        foundingGrants = []
        defer { compare() }
        guard let founding = try vault.unfinishedSyncFounding() else { return try vault.syncBinding()?.hasEnded ?? true }
        if try vault.endSyncFounding(founding.binding) { return true }
        return try await withCoordinator { coordinator in
            // Read again, because the call that ran may have stored one since.
            guard let founding = try vault.unfinishedSyncFounding(), try await !isFounded(founding, coordinator),
                  let found = founding.found else { return false }
            let name = try SyncStatement(bytes: found).recordName.text
            do {
                try await coordinator.refresh()
                // There without its tip: the next try writes that.
                if try vault.syncChainRows(binding: founding.binding).staged.contains(where: { $0.name == name }) { return false }
            } catch SyncTransportError.zoneMissing {}
            return try vault.endSyncFounding(founding.binding, absent: found)
        }
    }

    /// Whether the Found is on the chain, which only CloudKit can say while one is stored: an answer may have been lost. It
    /// is read by name, and the Found is sent again only while the consent of this run stands.
    private func isFounded(_ founding: SyncUnfinishedFounding, _ coordinator: SyncCoordinator) async throws -> Bool {
        if founding.isFounded || founding.found == nil { return founding.isFounded }
        do { return try await coordinator.finishAppend(approvedBy: foundingGrants.last) != nil } catch SyncTransportError.zoneMissing { return false }
    }

    /// Off the main actor: it seals every credential, and waits for the agents' operations to end.
    private nonisolated static func finish(_ binding: Data, in vault: Vault) async throws { try vault.finishSyncFounding(binding) }
}
