import AskKeyDevices
import AskKeyVault
import Foundation

/// A library to found, and this Mac as its founder: what the person consents to, and what the Found then says.
struct SyncFounding: Equatable, Sendable {
    let libraryID: SyncID
    let founder: SyncStatement.Member
    /// The iCloud account that was verified when it was prepared. The library is founded there or nowhere.
    let userRecordName: String

    /// What the consent has to cover, alone or with the Add of the first other Mac.
    var operation: SyncApprovedOperation { .found(founder) }
}

/// Whether something carries a founding on, or why the last step stopped.
enum SyncFoundingProgress {
    case running
    case stopped(any Error)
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
        if let problem = accountProblem(accountName) { throw SyncUnavailable(state: .waiting(problem)) }
        guard let card, let accountName else { throw DeviceIdentityError.unusable }
        return SyncFounding(libraryID: .random(), founder: .init(card: card, headID: .random(), displayName: displayName),
                            userRecordName: accountName)
    }

    /// Founds it, while this Mac is in no library and no other founding or join stands. `grant` covers its `operation`.
    /// What stops it leaves the founding for `resumeFounding`.
    func found(_ founding: SyncFounding, allowRemote: Bool, approvedBy grant: SyncSignatureGrant) async throws {
        try begin(founding, allowRemote: allowRemote)
        try await resumeFounding { _ in grant }
    }

    /// The first step alone, with the `enrollment` of the first other Mac if it is founded for one. `resumeFounding` goes on.
    /// `gone`: the binding that it replaces (`goneBinding`).
    func begin(_ founding: SyncFounding, allowRemote: Bool, enrollment: SyncEnrollment? = nil, replacing gone: Data? = nil) throws {
        if let problem = accountProblem(founding.userRecordName) { throw SyncUnavailable(state: .waiting(problem)) }
        try endUnfinishedElsewhere()
        _ = try vault.beginSyncFounding(libraryID: founding.libraryID, as: founding.founder, allowRemote: allowRemote,
                                        userRecordName: founding.userRecordName, enrollment: enrollment, replacing: gone)
    }

    /// Goes on with the founding that stands, from the step at which it stopped, in the management session. `consent` is
    /// asked only when the Found has to be sent, for exactly the founder that was stored. Returns once this Mac is a member.
    func resumeFounding(_ consent: @MainActor (SyncFounding) async throws -> SyncSignatureGrant) async throws {
        try await tellingProgress { try await carryFoundingOn(consent) }
    }

    /// `foundingProgress` says that it runs, and then how it ended.
    private func tellingProgress<T>(_ step: () async throws -> T) async throws -> T {
        foundingSteps += 1
        foundingProgress = .running
        func end(_ error: (any Error)?) {
            foundingSteps -= 1
            if foundingSteps == 0 { foundingProgress = error.map(SyncFoundingProgress.stopped) }
        }
        do {
            let result = try await step()
            end(nil)
            return result
        } catch {
            end(error)
            throw error
        }
    }

    private func carryFoundingOn(_ consent: @MainActor (SyncFounding) async throws -> SyncSignatureGrant) async throws {
        let ends = foundingEnds
        // Nobody who has given it up meanwhile finds this Mac a member. The founding stays for them, as `endFounding` says.
        func requireStanding() throws { if ends != foundingEnds { throw DeviceIdentityError.authenticationCancelled } }
        try await withCoordinator { coordinator in
            guard let stored = try vault.unfinishedSyncFounding() else { return }
            if try await !isFounded(stored, coordinator) {
                let founding = SyncFounding(libraryID: stored.libraryID, founder: stored.founder, userRecordName: stored.userRecordName)
                let grant = try await consent(founding)
                do { try requireStanding() } catch {
                    grant.end()
                    throw error
                }
                foundingGrants.append(grant)
                try await coordinator.found(founding.founder, approvedBy: grant)
            }
            try requireStanding()
            do { try await Self.finish(stored.binding, in: vault) } catch SyncStorageError.bindingEnded {
                // Unless another call has finished it.
                guard try vault.syncBinding()?.isMember == true else { throw SyncStorageError.bindingEnded }
            }
        }
        foundingGrants = []
    }

    /// The person gives the founding up. False if the library stays: CloudKit has it, with this Mac alone, and whoever asked
    /// goes on with the founding. Once a Found is stored, CloudKit may have it, so only a complete read lets go of it. Without one
    /// this throws, and the founding stays as it is.
    ///
    /// While another account is signed in, no read can say it, and the founding goes (`endUnfinishedElsewhere`).
    func endFounding() async throws -> Bool { try await tellingProgress { try await giveFoundingUp() } }

    private func giveFoundingUp() async throws -> Bool {
        endFoundingConsents()
        defer { compare() }
        func isGone() throws -> Bool { try vault.syncBinding()?.hasEnded ?? true }
        guard let founding = try vault.unfinishedSyncFounding() else { return try isGone() }
        if try vault.endSyncFounding(founding.binding, isElsewhere: isElsewhere(founding.userRecordName)) { return true }
        return try await withCoordinator { coordinator in
            // Read again, because the call that ran may have stored one since.
            guard let founding = try vault.unfinishedSyncFounding() else { return try isGone() }
            guard try await !isFounded(founding, coordinator), let found = founding.found else { return false }
            let name = try SyncStatement(bytes: found).recordName.text
            do {
                try await coordinator.refresh()
                // There without its tip: the next try writes that.
                if try vault.syncChainRows(binding: founding.binding).staged.contains(where: { $0.name == name }) { return false }
            } catch SyncTransportError.zoneMissing {}
            return try vault.endSyncFounding(founding.binding, absent: found)
        }
    }

    private func endFoundingConsents() {
        foundingEnds += 1
        for grant in foundingGrants { grant.end() }
        foundingGrants = []
    }

    /// Makes room for another library where nobody can ask what became of the last one: a founding, or a join that the
    /// person has cancelled, of another account than the one that is signed in. It ends on this Mac only. A library that is
    /// there stays in that account, and lists this Mac if the Found or its Add got through.
    func endUnfinishedElsewhere() throws {
        if let founding = try vault.unfinishedSyncFounding(), isElsewhere(founding.userRecordName) {
            endFoundingConsents()
            _ = try vault.endSyncFounding(founding.binding, isElsewhere: true)
            compare()
        }
        if let join = try vault.unfinishedSyncJoin(), join.consentEnds != nil, isElsewhere(join.userRecordName) {
            try vault.endSyncEnrollment(join.enrollment.transcript, from: join.enrollment.state, libraryIsGone: true)
            compare()
        }
    }

    private func isElsewhere(_ account: String) -> Bool { accountProblem(account) == .accountChanged }

    /// Whether the Found is on the chain, which only CloudKit can say while one is stored: an answer may have been lost. It
    /// is read by name, and the Found is sent again only while the consent of this run stands.
    private func isFounded(_ founding: SyncUnfinishedFounding, _ coordinator: SyncCoordinator) async throws -> Bool {
        if founding.isFounded || founding.found == nil { return founding.isFounded }
        do { return try await coordinator.finishAppend(approvedBy: foundingGrants.last) != nil } catch SyncTransportError.zoneMissing { return false }
    }

    /// Off the main actor: it seals every credential, and waits for the agents' operations to end.
    private nonisolated static func finish(_ binding: Data, in vault: Vault) async throws { try vault.finishSyncFounding(binding) }
}
