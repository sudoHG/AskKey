import AskKeyDevices
import AskKeyVault
import Foundation

/// Why this Mac may not create, replace or remove the recovery key now.
enum SyncRecoveryKeyRefusal: Error, Equatable {
    /// The chain goes on in a format that only an update reads.
    case needsNewerVersion
    /// This Mac may have been removed, or a fork is open.
    case frozen
    /// This Mac lacks an epoch key, so the envelopes that it would issue would lack it too.
    case envelopeMissing
    /// The Rotate for a Leave comes first. The flow appends it, so nobody is told (`appendAfterLeaves`).
    case leavePending
}

extension SyncChainPass {
    /// Why no Recovery may follow this chain now. An item that failed, or has not arrived, is no reason. What a head says
    /// counts also when the freeze could not be stored.
    func recoveryKeyRefusal(in vault: Vault) throws -> SyncRecoveryKeyRefusal? {
        if needsNewerVersion { return .needsNewerVersion }
        if try chain.hasOpenFork || !evidence.isEmpty || vault.syncBinding()?.freeze != nil { return .frozen }
        if !missingEnvelopes.isEmpty { return .envelopeMissing }
        return chain.state.pendingLeaves.isEmpty ? nil : .leavePending
    }
}

/// One statement that changes the recovery key, as `SyncRecoveryKeyFlow` appends it: the three Recovery statements here,
/// and the Remove that replaces the key (`SyncRemoval`).
struct SyncRecoveryKeyChange: Sendable {
    typealias Draft = @Sendable (SyncChainPass, SyncRecoveryKey) throws -> SyncChainDraft?

    enum Kind: Sendable {
        /// Sets a new key, which is shown once. `draft` says nil once the change no longer applies.
        case setting(operation: @Sendable (SyncRecoveryPublicKeys) -> SyncApprovedOperation, draft: Draft)
        /// Removes the key that this statement had set.
        case removing(SyncDigest, draft: @Sendable (SyncChainPass) throws -> SyncChainDraft?)
    }

    /// The reason that the system authentication shows.
    let action: ManagementAuthenticationAction
    let kind: Kind
    /// Throws why the change may not go now, before the person is asked for anything. The draft judges it again.
    let check: @Sendable (SyncCoordinator) async throws -> Void
    /// What a Remove that comes with the change keeps of the consent, in the binding that it was given for, before anything is
    /// signed. If it throws, there is none.
    var onConsent: (@MainActor @Sendable (_ binding: Data) throws -> Void)?
    /// The consent is over. If the change no longer applies, the Remove goes on without the key.
    var onEnd: (@MainActor @Sendable (_ noLongerApplies: Bool) -> Void)?

    /// The first key of a library, or the first since one was removed.
    static func create(in vault: Vault) -> Self {
        Self(action: .createRecoveryKey,
             kind: .setting(operation: { .setRecoveryKey($0) }, draft: { try $0.draft(for: .setRecoveryKey($1), in: vault) }),
             check: { try await $0.checkRecoveryKey(isSetBy: nil) })
    }

    /// Replaces the key that `statement` had set, which the person saw (`SyncRecoveryKeyStatus`).
    static func replace(_ statement: SyncDigest, in vault: Vault) -> Self {
        Self(action: .replaceRecoveryKey,
             kind: .setting(operation: { .replaceRecoveryKey($0) },
                            draft: { try $0.draft(for: .replaceRecoveryKey(statement, with: $1), in: vault) }),
             check: { try await $0.checkRecoveryKey(isSetBy: statement) })
    }

    static func remove(_ statement: SyncDigest, in vault: Vault) -> Self {
        Self(action: .removeRecoveryKey, kind: .removing(statement) { try $0.draft(for: .removeRecoveryKey(statement), in: vault) },
             check: { try await $0.checkRecoveryKey(isSetBy: statement) })
    }
}

private extension SyncCoordinator {
    /// Throws why this Mac may not change the key that `statement` had set, or set the first one. Before the chain was
    /// followed for the first time in this run there is only the stored freeze to judge by, and the append reads the chain
    /// before it asks for a draft.
    func checkRecoveryKey(isSetBy statement: SyncDigest?) throws {
        guard let pass else {
            if try vault.syncBinding()?.freeze != nil { throw SyncRecoveryKeyRefusal.frozen }
            return
        }
        guard pass.update.ended == nil else { throw SyncCoordinatorError.changeNoLongerApplies }
        if let refusal = try pass.recoveryKeyRefusal(in: vault), refusal != .leavePending { throw refusal }
        guard pass.chain.state.recoveryKey?.statement == statement else { throw SyncCoordinatorError.changeNoLongerApplies }
    }
}

/// Creates, replaces or removes the recovery key (credential-sync spec → Recovery key, rotation and restore). The steps, and
/// what a stop after each leaves:
///
/// 1. The new key, in memory only, and one system authentication for the statement that sets it. Nothing.
/// 2. The statement, stored in one commit with the marker that says "unsaved" of its key. The key is gone then, so the
///    statement is not sent any more. It stays stored until another one takes its place, because CloudKit may have it already
///    (`SyncCoordinator.dropOvertakenAppend`). If it is on the chain, its key is unsaved.
/// 3. The statement on the chain. From here on the key is shown. A stop leaves it unsaved, and the person replaces it.
/// 4. The person has typed the key's last group, and the statement leaves the marker.
///
/// Until the third step whatever fails, but for a change that no longer applies, leaves the key and its consent for another
/// try, which asks for no authentication.
@Observable
@MainActor
final class SyncRecoveryKeyFlow: Identifiable {
    enum Phase: Equatable {
        /// Nothing is asked for or stored yet, or what was failed for good.
        case ready
        case working
        /// The person has consented, and the statement is not on the chain yet. `proceed` tries again.
        case unfinished
        /// The new key is on the chain, and waits for the person to save it.
        case showing
        case ended(End)
    }

    enum End: Equatable {
        /// The key is saved, or the removed one is gone.
        case done
        /// The person cancelled the authentication.
        case cancelled
        /// Another member has changed the key, also while it was shown: it is not to be kept then. A Remove goes on without it.
        case noLongerApplies
        /// The flow was closed, or its management session ended.
        case closed
    }

    private(set) var phase = Phase.ready
    /// Why the last step failed.
    private(set) var failure: (any Error)?
    /// What the person has typed of the key's last group.
    var confirmation = ""

    @ObservationIgnored private let change: SyncRecoveryKeyChange
    @ObservationIgnored private let flows: SyncRecoveryKeyFlows
    @ObservationIgnored private var consent: Consent?
    @ObservationIgnored private var isConfirming = false

    private struct Consent {
        let grant: SyncSignatureGrant
        let key: SyncNewRecoveryKey?
        let session: UInt64
        let binding: Data
        /// The statement that set the key, once it is on the chain.
        var statement: SyncDigest?
    }

    fileprivate init(_ change: SyncRecoveryKeyChange, _ flows: SyncRecoveryKeyFlows) { (self.change, self.flows) = (change, flows) }

    /// The new key as the person writes it down, once it is on the chain and until they have confirmed it.
    var recoveryKey: String? { phase == .showing && isSessionOpen ? consent?.key?.text.groupedText : nil }
    var isConfirmed: Bool { RecoveryKeyConfirmation.isLastGroup(confirmation, of: recoveryKey) }

    /// Asks for the consent and appends the statement, or tries again to append it. Returns once `phase` says what became
    /// of it.
    func proceed() async {
        guard phase == .ready || phase == .unfinished else { return }
        (phase, failure) = (.working, nil)
        noteActivity()
        do {
            if consent == nil { try await approve() }
            try await append()
        } catch {
            guard phase == .working else { return }
            guard consent == nil || isSessionOpen else { return end() }
            switch error {
            case SyncCoordinatorError.changeNoLongerApplies: end(.noLongerApplies)
            // Before the consent the person has cancelled. After it the grant signs nothing more, and nothing is stored.
            case DeviceIdentityError.authenticationCancelled where consent == nil: end(.cancelled)
            case DeviceIdentityError.authenticationCancelled:
                discard()
                (phase, failure) = (.ready, error)
            default: (phase, failure) = (consent == nil ? .ready : .unfinished, error)
            }
        }
    }

    private func approve() async throws {
        let vault = flows.vault, key: SyncNewRecoveryKey?, operation: SyncApprovedOperation
        guard let session = vault.managementSessionID else { throw VaultError.managementAuthenticationRequired }
        var library: (id: SyncID, binding: Data)?
        try await flows.withCoordinator { [change] coordinator in
            try await change.check(coordinator)
            library = (coordinator.libraryID, await coordinator.bindingID)
        }
        guard phase == .working, let library else { throw DeviceIdentityError.authenticationCancelled }
        switch change.kind {
        case .setting(let approved, _):
            let new = try vault.makeSyncRecoveryKey()
            (key, operation) = (new, approved(new.key.publicKeys))
        case .removing: (key, operation) = (nil, .removeRecoveryKey)
        }
        let grant = try await SyncSignatureAuthorization(vault: vault, authenticate: flows.window.authenticate)
            .grant([operation], in: library.id, reason: change.action.reasonKey)
        // Closed meanwhile.
        guard phase == .working else { return grant.end() }
        do { try change.onConsent?(library.binding) } catch {
            grant.end()
            throw error
        }
        consent = Consent(grant: grant, key: key, session: session, binding: library.binding)
    }

    /// Whether the change got through is what the followed path says, whatever a call returns or throws: a statement that was
    /// found may be another flow's, and the answer to one that is there may have been lost. An append first finishes what an
    /// earlier try has stored, which nobody judges again, so what refuses the change is asked for before each.
    private func append() async throws {
        guard phase == .working, let consent else { return }
        let grant = consent.grant, kind = change.kind, key = consent.key?.key
        var statement: SyncDigest?
        try await flows.withCoordinator { [change] coordinator in
            func isDone() async -> Bool {
                switch kind {
                case .setting:
                    statement = await coordinator.statement(setting: key)
                    return statement != nil
                case .removing(let setting, _): return await coordinator.hasNoRecoveryKey(of: setting)
                }
            }
            if await isDone() { return }
            try await change.check(coordinator)
            do {
                try await coordinator.appendAfterLeaves(approvedBy: grant) { pass in
                    switch kind {
                    case .setting(_, let draft): try key.flatMap { try draft(pass, $0) }
                    case .removing(_, let draft): try draft(pass)
                    }
                }
            } catch {
                if await isDone() { return }
                throw error
            }
            guard await isDone() else { throw SyncCoordinatorError.changeNoLongerApplies }
        }
        // Closed meanwhile: then the key is unsaved.
        guard phase == .working else { return }
        guard isSessionOpen else { return end() }
        grant.end()
        guard key != nil else { return end(.done) }
        self.consent?.statement = statement
        phase = .showing
        noteActivity()
    }

    /// Puts the key on the clipboard, which is cleared after the usual time.
    func copyRecoveryKey() {
        guard let recoveryKey else { return }
        noteActivity()
        flows.window.copy(recoveryKey)
    }

    /// Typing and reading keep the management session open while the key is on screen, in the window and in the Vault.
    func noteActivity() {
        flows.window.noteActivity()
        try? flows.vault.renewManagementSession()
    }

    /// The person has typed the key's last group: it is saved, and nothing keeps it any more. If this Mac has followed the chain
    /// to another key since, there is nothing to save. Without a coordinator nobody says so, and the person has this one.
    func confirm() async {
        guard phase == .showing, !isConfirming, let consent, let key = consent.key?.key, let statement = consent.statement else {
            return
        }
        guard isSessionOpen else { return end() }
        guard isConfirmed else { return }
        noteActivity()
        isConfirming = true
        defer { isConfirming = false }
        let isAnother = await flows.coordinator()?.hasAnotherRecoveryKey(than: key) ?? false
        // Closed meanwhile.
        guard phase == .showing else { return }
        guard isSessionOpen else { return end() }
        guard !isAnother else { return end(.noLongerApplies) }
        do {
            try flows.vault.confirmSyncRecoveryKey(statement, binding: consent.binding)
        } catch SyncStorageError.bindingEnded {
            // There is no library any more that could say "unsaved".
        } catch {
            failure = error
            return
        }
        flows.onConfirm()
        end(.done)
    }

    /// The flow is closed. What was stored is not sent any more, and a key that is on the chain, or arrives there late, is
    /// unsaved.
    func end() { end(.closed) }

    private func end(_ end: End) {
        if case .ended = phase { return }
        phase = .ended(end)
        discard(noLongerApplies: end == .noLongerApplies)
        flows.letGo(of: self)
    }

    private func discard(noLongerApplies: Bool = false) {
        let hadConsent = consent != nil
        consent?.grant.end()
        (consent, confirmation) = (nil, "")
        if hadConsent { change.onEnd?(noLongerApplies) }
    }

    private var isSessionOpen: Bool { consent.map { $0.session == flows.vault.managementSessionID } ?? false }
}

private extension SyncCoordinator {
    /// The statement on the followed path that set `key`, while that is the one that is set.
    func statement(setting key: SyncRecoveryKey?) -> SyncDigest? {
        guard let current = pass?.chain.state.recoveryKey, current.publicKeys == key?.publicKeys else { return nil }
        return current.statement
    }

    /// The key that `statement` had set is not set any more.
    func hasNoRecoveryKey(of statement: SyncDigest) -> Bool {
        pass.map { $0.chain.state.recoveryKey?.statement != statement } ?? false
    }

    func hasAnotherRecoveryKey(than key: SyncRecoveryKey) -> Bool { pass != nil && statement(setting: key) == nil }
}

/// Opens the flows that change the recovery key, one at a time, and holds what they need.
@MainActor
final class SyncRecoveryKeyFlows {
    /// What a flow needs of the management window.
    struct Window {
        /// The system authentication, for a reason with its arguments.
        var authenticate: @MainActor (String, [String]) async -> ManagementAuthenticationResult
        /// Keeps the management session open.
        var noteActivity: @MainActor () -> Void
        /// Copies a text and clears the clipboard after the usual time.
        var copy: @MainActor (String) -> Void
    }

    /// Hands the coordinator that runs now to one step of a flow.
    typealias WithCoordinator = @MainActor (_ step: @MainActor (SyncCoordinator) async throws -> Void) async throws -> Void

    let vault: Vault
    fileprivate let window: Window
    fileprivate let withCoordinator: WithCoordinator
    /// The same for a look at what it knows: nil, and no wait, while there is none.
    fileprivate let coordinator: @MainActor () -> SyncCoordinator?
    /// A key is not unsaved any more.
    fileprivate let onConfirm: @MainActor () -> Void
    /// The flow that is open.
    private(set) var open: SyncRecoveryKeyFlow?

    init(vault: Vault, window: Window, coordinator: @escaping @MainActor () -> SyncCoordinator?,
         onConfirm: @escaping @MainActor () -> Void = {}, withCoordinator: @escaping WithCoordinator) {
        (self.vault, self.window, self.coordinator) = (vault, window, coordinator)
        (self.onConfirm, self.withCoordinator) = (onConfirm, withCoordinator)
    }

    /// Over the coordinator that this Mac's sync has, whichever that is at each step.
    convenience init(_ services: SyncServices, window: Window) {
        self.init(vault: services.vault, window: window, coordinator: { services.running?.coordinator },
                  onConfirm: { services.readStatusAgain() }, withCoordinator: { try await services.withCoordinator($0) })
    }

    /// Nil while another one is open.
    func begin(_ change: SyncRecoveryKeyChange) -> SyncRecoveryKeyFlow? {
        guard open == nil else { return nil }
        let flow = SyncRecoveryKeyFlow(change, self)
        open = flow
        return flow
    }

    /// It has ended. Each holds the other until then.
    fileprivate func letGo(of flow: SyncRecoveryKeyFlow) { if open === flow { open = nil } }

    /// The management session has ended, and the open flow with it.
    func managementSessionEnded() { open?.end() }
}

extension SyncRecoveryKeyFlows.Window {
    /// As the backup export has it.
    init(_ model: VaultViewModel) {
        self.init(
            authenticate: { [weak model] reason, arguments in
                await model?.deviceOwnerAuthentication(reason: reason, arguments: arguments) ?? .cancelled
            },
            noteActivity: { [weak model] in model?.renewBackupActivity() },
            copy: { [weak model] text in
                guard let model else { return }
                model.clipboard.copy(text, clearAfter: model.clipboardClearSeconds)
            })
    }
}
