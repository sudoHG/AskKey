import AskKeyBroker
import AskKeyDevices
import AskKeyVault
import Foundation

/// What Settings → Devices → Sync shows and does (credential-sync spec → Mac App and copy). What sync does, an enrollment and
/// every rule about them belong to `SyncServices` and `SyncEnrollmentMember`. This reads what only the vault says, holds the
/// sheet that is open, and passes on what the person does. It lives as long as the device coordinator, and reads nothing
/// between two visits to Settings.
@Observable
@MainActor
final class SyncSettingsViewModel {
    /// What runs, so that a second press of its button does nothing.
    private enum Action: Hashable {
        case cancelBegun, setAllowRemote
        case dismiss(SyncSettingsActions.Dismissal)
    }

    /// What the group and the sheet follow.
    private struct Sources: Equatable {
        let state: SyncServicesState
        let enrollment: SyncEnrollmentMemberState
        let phase: SyncEnrollmentPhase?
        let isManaging: Bool
    }

    /// What one read of the vault brings.
    private struct Reading: Sendable {
        let members: SyncMembers
        /// Nil in no library.
        let allowRemote: SyncAllowRemoteValue?
    }

    let devices: DevicesSettingsModel
    @ObservationIgnored let sync: SyncServices
    @ObservationIgnored let enrollment: SyncEnrollmentMember
    @ObservationIgnored let clipboard: ClipboardController
    /// Whose page this is on: its credentials, its system prompt and its alert.
    @ObservationIgnored private(set) weak var window: VaultViewModel?

    /// **Add a Mac to Sync**, while it is open (`SyncSettingsViewModel+Add.swift`).
    var sheet: AddSheet?
    @ObservationIgnored var copied: CopiedLink?

    /// As last read. What was read before stays until the next read has returned.
    private var reading: Reading?
    private var acting: Set<Action> = []
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var followed: Sources?
    /// Counts the visits, so that what still follows for an earlier one stops.
    @ObservationIgnored private var visits = 0
    @ObservationIgnored private var read: Task<Void, Never>?
    @ObservationIgnored private var readsAgain = false
    /// This visit has not yet asked again what became of a founding that was cancelled.
    @ObservationIgnored private var mayAskAgain = false

    /// Nil in a build without CloudKit.
    init?(_ devices: DevicesSettingsModel, clipboard: ClipboardController? = nil) {
        guard let sync = devices.coordinator.sync, let enrollment = devices.coordinator.enrollment else { return nil }
        (self.devices, self.sync, self.enrollment, self.clipboard) = (devices, sync, enrollment, clipboard ?? ClipboardController())
    }

    // MARK: Values

    /// Nothing is known before the first read, and the group shows nothing then.
    func values(in window: VaultViewModel) -> SyncSettingsValues {
        var values = SyncSettingsValues(state: reading == nil ? .undetermined : sync.state, availability: devices.availability,
                                        account: devices.coordinator.account)
        values.isPairing = devices.coordinator.pairing != nil || devices.coordinator.syncPairing != nil
        if let reading {
            let members = reading.members
            (values.admissions, values.ownAdmission, values.behind) = (members.entries, members.ownAdmission, members.notUpdated)
            (values.notices, values.isEndDismissed, values.allowRemote) = (members.notices, members.isEndDismissed, reading.allowRemote)
        }
        let credentials = window.credentials + window.recycledCredentials
        values.credentials = Dictionary(credentials.map { ($0.id, SyncCredentialLabel($0)) }) { first, _ in first }
        values.begun = begun
        // Drawn again when it begins and when it ends, so that the switch goes back to the stored value.
        values.isSettingAllowRemote = acting.contains(.setAllowRemote)
        return values
    }

    private var begun: SyncBegun? {
        switch enrollment.state {
        case .adding(let mac, let obstacle): SyncBegun(step: .adding(mac: mac), stop: obstacle.flatMap(SyncStop.init))
        case .ending(_, let obstacle):
            SyncBegun(step: .cancellingAdd, stop: obstacle.flatMap(SyncStop.init), isCancelling: acting.contains(.cancelBegun))
        case .idle, .preparing, .pairing, .sessionEnded, .refused, .added, .notAdded, .unreadable: nil
        }
    }

    /// Closures without a flow yet are nil, and their buttons are not drawn: joining and the merge come with T15, part 2b, and
    /// **Ignore…** with T16a.
    var actions: SyncSettingsActions {
        SyncSettingsActions(
            addMac: { Task { await self.addMac() } },
            joinLibrary: nil,
            continueAdd: { Task { await self.continueAdd() } },
            reviewMerge: nil,
            cancelBegun: { Task { await self.cancelBegun() } },
            dismiss: { dismissal in Task { await self.dismiss(dismissal) } },
            ignoreSetAside: nil,
            setAllowRemote: { isOn in Task { await self.setAllowRemote(isOn) } })
    }

    // MARK: A visit

    func pageOpened(in window: VaultViewModel) {
        (self.window, isOpen, followed, mayAskAgain) = (window, true, nil, true)
        visits += 1
        follow(visits)
    }

    /// Without its sheet nobody can go on with a pairing, so it ends. An Add that the other Mac has confirmed goes on.
    func pageClosed() {
        // The last phase may hold a code.
        (isOpen, followed) = (false, nil)
        if sheet != nil { leaveSheet() }
    }

    /// Follows the services and the enrollment for as long as the page is open.
    private func follow(_ visit: Int) {
        guard isOpen, visit == visits else { return }
        let now = withObservationTracking {
            Sources(state: sync.state, enrollment: enrollment.state, phase: enrollment.pairing?.phase,
                    isManaging: window?.hasManagementSession == true)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow(visit) }
        }
        let before = followed
        followed = now
        sheet?.follow(now.phase)
        if now.isManaging { settleSheet() } else if sheet != nil { leaveSheet() }
        if now.state != before?.state || now.enrollment != before?.enrollment { readAgain() }
        // Before this Mac is a member, nothing asks CloudKit again by itself.
        if mayAskAgain, now.state == .unfinished, case .ending = now.enrollment {
            mayAskAgain = false
            Task { await cancelBegun() }
        }
    }

    // MARK: Reading

    /// Off the main actor, because a pass of the coordinator may hold the database for long. One read runs at a time, and what
    /// is asked for meanwhile is one more.
    func readAgain() {
        guard isOpen else { return }
        readsAgain = true
        guard read == nil else { return }
        read = Task {
            while readsAgain, isOpen {
                readsAgain = false
                let vault = sync.vault
                let result = await SyncServices.stored {
                    let members = try vault.syncMembers()
                    // What this cannot read, the services take for off too.
                    return Reading(members: members, allowRemote: members.libraryID.map { (try? vault.syncAllowRemote(libraryID: $0)) ?? .refused })
                }
                // Without the vault the services still say why.
                reading = (try? result.get()) ?? reading ?? Reading(members: SyncMembers(), allowRemote: nil)
            }
            read = nil
        }
    }

    // MARK: Actions of the group

    func cancelBegun() async {
        await act(.cancelBegun) { await enrollment.cancel() }
    }

    func dismiss(_ dismissal: SyncSettingsActions.Dismissal) async {
        let notice: SyncMemberNotice
        switch dismissal {
        case .end: notice = .ended
        case .notice(let told): notice = told
        // A join that nobody answered is T15's, part 2b.
        case .declined: return
        }
        await act(.dismiss(dismissal)) { [vault = sync.vault] in
            try await Self.offMain { try vault.dismissSyncNotice(notice) }
        }
    }

    /// A **Cancel** came too late. The enrollment forgets whom it has added, so the binding keeps it, as a notice.
    func keepLateCancel(of admission: SyncDigest) async {
        let vault = sync.vault
        // Without it the enrollment says it still, and the next visit tries again.
        guard (try? await Self.offMain { try vault.noteLateSyncCancel(of: admission) }) != nil else { return }
        if sheet == nil, case .added(let mac) = enrollment.state, mac.admission == admission { enrollment.dismiss() }
    }

    /// **Use Allow from other Macs**. The switch shows the stored value until this has ended.
    func setAllowRemote(_ isOn: Bool) async {
        guard let window, let library = reading?.members.libraryID else { return }
        await act(.setAllowRemote) { [vault = sync.vault] in
            if isOn {
                guard let authenticator = await window.confirmDeviceOwner(reason: SyncPermissionCopy.turnOnReason) else { return }
                try await Self.offMain { _ = try vault.turnOnSyncAllowRemote(libraryID: library, using: authenticator) }
            } else {
                try await Self.offMain { _ = try vault.turnOffSyncAllowRemote(libraryID: library) }
            }
            // It may have changed the permission of every credential.
            window.reloadCredentials()
        }
    }

    private func act(_ action: Action, _ body: () async throws -> Void) async {
        guard acting.insert(action).inserted else { return }
        do { try await body() } catch { window?.errorMessage = appLocalized("That didn't work. Try again.") }
        acting.remove(action)
        readAgain()
    }

    private nonisolated static func offMain<T: Sendable>(_ body: @Sendable () throws -> T) async throws -> T { try body() }
}

private extension SyncCredentialLabel {
    init(_ credential: ManagedTextCredential) {
        // One with a single value has its mapping beside it, and no components.
        let mapping = credential.environmentVariable.flatMap { DeliveryEnvironmentPolicy.denies($0) ? $0 : nil }
        self.init(name: credential.name, deniedMapping: DeliveryEnvironmentPolicy.firstDenied(credential.components.map(\.delivery)) ?? mapping)
    }
}
