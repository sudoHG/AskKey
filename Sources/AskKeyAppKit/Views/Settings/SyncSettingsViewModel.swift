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
    enum Action: Hashable {
        case cancelBegun, setAllowRemote, declineRecoveryKey, continueFounding, keepOldLibrary
        case dismiss(SyncSettingsActions.Dismissal)
    }

    /// What the group and the sheet follow.
    private struct Sources: Equatable {
        let state: SyncServicesState
        let enrollment: SyncEnrollmentMemberState
        let phase: SyncEnrollmentPhase?
        let join: SyncJoinState?
        /// What the Join sheet shows, which may also hold a code.
        let joinStage: SyncJoinValues.Stage?
        /// Where the flow for the recovery key stands. Neither its key nor what is typed of it.
        let recoveryKey: SyncRecoveryKeyFlow.Phase?
        let offersRecoveryKey: Bool
        /// Where the restore stands. The key is not part of it.
        let restore: SyncRestoreFlow.Phase?
        /// Where each Remove and a Leave stand.
        let removals: [SyncDigest: SyncRemovalState]
        let leaving: SyncLeavingState
        let deletion: SyncLibraryDeletionState
        /// The rows beside an open Start Over can still be decided.
        let decisions: SyncDecisions?
        let isManaging: Bool
        let canStart: Bool?
    }

    /// What one read of the vault brings.
    private struct Reading: Sendable {
        let members: SyncMembers
        /// Nil in no library.
        let allowRemote: SyncAllowRemoteValue?
        /// The founding has left the offer to create a recovery key.
        let offersRecoveryKey: Bool
        /// The Macs that left or were removed.
        let departures: [SyncDeparture]
        /// A founding has begun and not ended.
        let isFounding: Bool
    }

    let devices: DevicesSettingsModel
    @ObservationIgnored let sync: SyncServices
    @ObservationIgnored let enrollment: SyncEnrollmentMember
    @ObservationIgnored let join: SyncEnrollmentJoin
    @ObservationIgnored let clipboard: ClipboardController
    /// For the backup before a restore.
    @ObservationIgnored let backup: BackupOperations
    /// Whose page this is on: its credentials, its system prompt and its alert.
    @ObservationIgnored private(set) weak var window: VaultViewModel?

    /// **Add a Mac to Sync**, while it is open (`SyncSettingsViewModel+Add.swift`).
    var sheet: AddSheet?
    /// **Continue** has not returned, also after its sheet was closed.
    var isResuming = false
    var copied: CopiedLink?
    /// **Join a Synced Library**, while it is open (`SyncSettingsViewModel+Join.swift`). There is one sheet at a time.
    var joinSheet: JoinSheet?
    /// What the person chose for Use Allow from other Macs, until this Mac has joined.
    var usesAllowRemote = true
    /// The person comes from the first-run page to join. The sheet opens by itself, once (`SyncSettingsViewModel+FirstRun.swift`).
    var wantsToJoin = false
    /// The same to restore.
    var wantsToRestore = false
    /// For the same person the page has yet to scroll to the group. Only the page takes that back, also when it closes.
    @ObservationIgnored var opensAtGroup = false
    /// The sheet or the question for the recovery key, while it is open (`SyncSettingsViewModel+RecoveryKey.swift`). An Add goes
    /// on to that sheet.
    var recoveryKeyStep: RecoveryKeyStep?
    /// **Remove…** of a Mac, while its sheet is open (`SyncSettingsViewModel+Remove.swift`). It goes on to the one for the key.
    var removeSheet: RemoveSheet?
    /// What the person has pressed for a Leave, and the last answer about a Mac that left (`SyncSettingsViewModel+Leave.swift`).
    var leaveStep: LeaveStep?
    var departureAnswer: DepartureAnswer?
    /// What the person has pressed for a Start Over or a deletion of the library (`SyncSettingsViewModel+Library.swift`).
    var libraryStep: LibraryStep?
    /// **Restore from iCloud…**, while its sheet is open, and the last answer about the library that it came from
    /// (`SyncSettingsViewModel+Restore.swift`).
    var restoreSheet: RestoreSheet?
    var oldLibraryAnswer: OldLibraryAnswer?
    /// The state in which the person has confirmed a new recovery key. It still calls that one unsaved.
    var confirmedIn: SyncServicesState?

    /// As last read. What was read before stays until the next read has returned.
    private var reading: Reading?
    var members: SyncMembers? { reading?.members }
    var offersRecoveryKey: Bool { reading?.offersRecoveryKey == true }
    var departures: [SyncDeparture] { reading?.departures ?? [] }
    var isFounding: Bool { reading?.isFounding == true }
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
    init?(_ devices: DevicesSettingsModel, clipboard: ClipboardController? = nil, backup: BackupOperations = .live) {
        let coordinator = devices.coordinator
        guard let sync = coordinator.sync, let enrollment = coordinator.enrollment, let join = coordinator.syncJoin else { return nil }
        (self.devices, self.sync, self.enrollment, self.join) = (devices, sync, enrollment, join)
        (self.clipboard, self.backup) = (clipboard ?? ClipboardController(), backup)
    }

    // MARK: Values

    /// Until this Mac is a member, each step of what has begun turns the services to `waiting` and back while they can't run, as
    /// under another account. What has begun gives the reason itself.
    var state: SyncServicesState {
        if case .waiting = sync.state, joining != nil || members?.isJoining == true || isFounding { return .unfinished }
        return sync.state
    }

    /// As once another Mac has removed this one. The group says who did it.
    var isInNoLibrary: Bool {
        switch state {
        case .noLibrary, .unfinished, .ended: true
        case .undetermined, .storageUnavailable, .unreadable, .waiting, .running: false
        }
    }

    /// Nothing is known before the first read, and the group shows nothing then.
    func values(in window: VaultViewModel) -> SyncSettingsValues {
        var values = SyncSettingsValues(state: reading == nil ? .undetermined : state, availability: devices.availability,
                                        account: devices.coordinator.account)
        values.isPairing = devices.coordinator.pairing != nil || devices.coordinator.syncPairing != nil
            || devices.coordinator.syncRestore != nil
        if let reading {
            let members = reading.members
            (values.admissions, values.ownAdmission, values.behind) = (members.entries, members.ownAdmission, members.notUpdated)
            (values.notices, values.isEndDismissed, values.allowRemote) = (members.notices, members.isEndDismissed, reading.allowRemote)
            values.declinedBy = members.declinedBy
        }
        let credentials = window.credentials + window.recycledCredentials
        values.credentials = Dictionary(credentials.map { ($0.id, SyncCredentialLabel($0)) }) { first, _ in first }
        values.begun = begun
        // Drawn again when it begins and when it ends, so that the switch goes back to the stored value.
        values.isSettingAllowRemote = acting.contains(.setAllowRemote)
        (values.decisions, values.isMarkingRevoked) = (window.syncDecisions.decisions, window.syncDecisions.isMarkingRevoked)
        values.library = libraryValues
        return values
    }

    /// Where a join stands that has begun and not ended.
    private var joining: SyncJoinStep? { join.state.flatMap(SyncJoinStep.init) }

    var begun: SyncBegun? {
        if let joining { return SyncBegun(step: .joining(joining), stop: join.state?.obstacle.flatMap(SyncStop.init)) }
        return switch enrollment.state {
        case .adding(let mac, let obstacle): SyncBegun(step: .adding(mac: mac), stop: obstacle.flatMap(SyncStop.init))
        case .ending(_, let obstacle):
            SyncBegun(step: .cancellingAdd, stop: obstacle.flatMap(SyncStop.init), isCancelling: acting.contains(.cancelBegun))
        case .idle, .preparing, .pairing, .sessionEnded, .refused, .added, .notAdded, .unreadable: founding
        }
    }

    var actions: SyncSettingsActions {
        SyncSettingsActions(
            addMac: { Task { await self.addMac() } },
            joinLibrary: { self.joinLibrary() },
            continueAdd: { Task { await self.continueBegun() } },
            reviewMerge: { self.reviewMerge() },
            cancelBegun: { Task { await self.cancelBegun() } },
            dismiss: { dismissal in Task { await self.dismiss(dismissal) } },
            ignoreSetAside: { Task { await self.window?.ignoreSyncSetAsideRecords() } },
            setAllowRemote: { isOn in Task { await self.setAllowRemote(isOn) } },
            decide: { self.window?.syncDecisions.open($0) },
            chooseList: { if self.hasSession() { self.window?.syncDecisions.chooser.open() } },
            markRevoked: { admission, entries in Task { await self.window?.markSyncEntriesRevoked(admission, entries) } },
            perform: { self.perform($0) })
    }

    // MARK: A visit

    func pageOpened(in window: VaultViewModel) {
        (self.window, isOpen, followed, mayAskAgain) = (window, true, nil, true)
        // One that has ended since asks nothing.
        if leavingState == .idle { leaveStep = nil }
        leaveOldLibrary()
        visits += 1
        follow(visits)
    }

    /// Without its sheet nobody can go on with a pairing, so it ends. An Add that the other Mac has confirmed goes on, and so
    /// does a join that this one has. What the system still asks is cancelled.
    func pageClosed() {
        // The last phase may hold a code.
        (isOpen, followed, wantsToJoin, wantsToRestore, opensAtGroup) = (false, nil, false, false, false)
        if sheet != nil { leaveSheet() }
        leaveJoinSheet()
        closeRemoveSheet()
        closeRestoreSheet()
        leaveOldLibrary()
        leaveTheLeave()
        closeLibraryQuestion()
        // The founding that the group shows asks too.
        startOver?.cancelPrompt()
        departureAnswer = nil
        join.isWatched = false
    }

    /// Follows the services and the enrollment for as long as the page is open.
    private func follow(_ visit: Int) {
        guard isOpen, visit == visits else { return }
        let now = withObservationTracking {
            Sources(state: state, enrollment: enrollment.state, phase: enrollment.pairing?.phase, join: join.state,
                    joinStage: joinValues?.stage, recoveryKey: recoveryKeyStep?.flow?.phase, offersRecoveryKey: offersRecoveryKey,
                    restore: restoreSheet?.flow.phase, removals: devices.coordinator.syncRemoval?.states ?? [:], leaving: leavingState,
                    deletion: deletionState, decisions: libraryStep?.subject == .startOver ? window?.syncDecisions.decisions : nil,
                    isManaging: window?.hasManagementSession == true, canStart: canStartNow)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow(visit) }
        }
        let before = followed
        followed = now
        sheet?.follow(now.phase)
        if now.isManaging { settleSheet() } else if sheet != nil { leaveSheet() }
        if now.isManaging { settleJoinSheet(at: now.joinStage, now.join) } else { leaveJoinSheet() }
        settleWish(now.canStart, isManaging: now.isManaging)
        if now.isManaging { settleRecoveryKey() } else { closeRemoveSheet() }
        if now.isManaging { settleRestoreSheet() } else { closeRestoreSheet(); leaveOldLibrary() }
        if now.isManaging { settleLeave(after: before?.leaving) } else {
            cancelLeave()
            startOver?.cancelPrompt()
        }
        // A deletion goes on without the session, and what it came to after its end is still to be read.
        if now.isManaging {
            settleLibraryQuestion()
            if let previous = before?.decisions, let decisions = now.decisions, decisions != previous { refreshUndecided() }
        } else if before?.isManaging == true { closeLibraryQuestion() }
        // It asks more often while the person sees it wait, and reads an old plan anew when they open it.
        let isWatched = switch joining {
        case .waiting?: true
        case .planReady?: joinSheet != nil
        case .cancelled?, .leaving?, nil: false
        }
        if join.isWatched != isWatched { join.isWatched = isWatched }
        // A join may begin and end between two looks of the services at what is stored.
        if now.state != before?.state || now.enrollment != before?.enrollment || (now.join == nil) != (before?.join == nil) { readAgain() }
        // Nor do the services look again for what a Remove has read of the chain.
        if let before, now.removals != before.removals {
            sync.readStatusAgain()
            readAgain()
        }
        // Before this Mac is a member, nothing asks CloudKit again by itself.
        if mayAskAgain, now.state == .unfinished, case .ending = now.enrollment {
            mayAskAgain = false
            Task {
                // A founding that it has left by now is the person's to give up.
                guard case .ending = enrollment.state else { return }
                await cancelBegun()
            }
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
                    return Reading(members: members, allowRemote: members.libraryID.map { (try? vault.syncAllowRemote(libraryID: $0)) ?? .refused },
                                   offersRecoveryKey: (try? vault.syncBinding())?.offersRecoveryKey == true,
                                   departures: ((try? vault.syncCredentialsToChange()) ?? []).map(SyncDeparture.init),
                                   isFounding: (try? vault.unfinishedSyncFounding()) != nil)
                }
                // Without the vault the services still say why.
                reading = (try? result.get()) ?? reading ?? Reading(members: SyncMembers(), allowRemote: nil, offersRecoveryKey: false,
                                                                    departures: [], isFounding: false)
            }
            read = nil
        }
    }

    func readToTheEnd() async {
        readAgain()
        await read?.value
    }

    // MARK: Actions of the group

    /// The vault's session can end before the window's, as after a long run. Then the page locks, because unlocking opens both.
    func hasSession() -> Bool {
        if devices.coordinator.managementSessionIsOpen() { return true }
        closeRemoveSheet()
        cancelLeave()
        window?.endManagementSession()
        return false
    }

    func cancelBegun() async {
        if showsFounding { return await cancelFounding() }
        await act(.cancelBegun) {
            guard joining != nil else { return await enrollment.cancel() }
            guard hasSession() else { return }
            // Without the consent nothing changes, and there is nothing to say.
            do { try await join.cancel() } catch DeviceIdentityError.authenticationCancelled {}
        }
    }

    func dismiss(_ dismissal: SyncSettingsActions.Dismissal) async {
        let notice: SyncMemberNotice
        switch dismissal {
        case .end: notice = .ended
        case .declined: notice = .declined
        case .notice(let told): notice = told
        }
        guard hasSession() else { return }
        await act(.dismiss(dismissal)) { [vault = sync.vault] in
            try await Self.offMain { try vault.dismissSyncNotice(notice) }
        }
    }

    /// **Use Allow from other Macs**. The switch shows the stored value until this has ended.
    func setAllowRemote(_ isOn: Bool) async {
        guard let window, let library = reading?.members.libraryID, hasSession() else { return }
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

    func act(_ action: Action, _ body: () async throws -> Void) async {
        guard acting.insert(action).inserted else { return }
        do { try await body() } catch { window?.errorMessage = appLocalized("That didn't work. Try again.") }
        acting.remove(action)
        readAgain()
    }

    nonisolated static func offMain<T: Sendable>(_ body: @Sendable () throws -> T) async throws -> T { try body() }
}

private extension SyncDeparture {
    init(_ exposure: SyncDepartureExposure) {
        self.init(admission: exposure.admission, mac: exposure.macName, asks: exposure.asks && !exposure.entries.isEmpty)
    }
}

private extension SyncCredentialLabel {
    init(_ credential: ManagedTextCredential) {
        // One with a single value has its mapping beside it, and no components.
        let mapping = credential.environmentVariable.flatMap { DeliveryEnvironmentPolicy.denies($0) ? $0 : nil }
        self.init(name: credential.name, deniedMapping: DeliveryEnvironmentPolicy.firstDenied(credential.components.map(\.delivery)) ?? mapping)
    }
}
