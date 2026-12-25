import AskKeyDevices
import AskKeyVault
import Foundation

/// **Create…**, **Replace…** and **Remove…** of the recovery key, and its offer after a founding (credential-sync spec →
/// Recovery key, rotation and restore). The sheet and the question show where a `SyncRecoveryKeyFlow` stands, which asks for
/// the system authentication itself, and close when that is nothing they have a screen for. Only the flow holds the new key and
/// what is typed of it.
extension SyncSettingsViewModel {
    /// What the person has opened, until it closes: the sheet, or the question for a removal.
    @Observable
    @MainActor
    final class RecoveryKeyStep {
        enum Kind: Equatable {
            /// **Create…** is still to be pressed.
            case offer
            /// The same, after a Remove has left no key. The last status may still have the one of this statement.
            case offerAfterRemoving(SyncDigest?)
            case create
            /// With the statement of the key that was on screen.
            case replace(SyncDigest), remove(SyncDigest)
            /// The same, with the Remove of a Mac, whose sheet shows it until the new key is there.
            case replaceRemoving(SyncDigest, SyncDigest, SyncStatement.Exposure)
        }

        let kind: Kind
        var isQuestion: Bool { if case .remove = kind { true } else { false } }
        var isOffer: Bool {
            switch kind {
            case .offer, .offerAfterRemoving: true
            case .create, .replace, .remove, .replaceRemoving: false
            }
        }
        fileprivate(set) var flow: SyncRecoveryKeyFlow?
        /// The key was on screen when another Mac has changed it or removed this one, so the person has to know.
        fileprivate var isOvertaken = false
        /// Awaits the flow. Its cancellation closes the system's prompt.
        fileprivate var call: Task<Void, Never>?

        fileprivate init(_ kind: Kind) { self.kind = kind }

        /// Why the flow waits for the person. Nil while it does not, and from the press on that lets it go on.
        var failure: (any Error)? {
            switch flow?.phase {
            case .ready, .unfinished: call == nil ? flow?.failure : nil
            case nil, .working, .showing, .ended: nil
            }
        }
    }

    private var flows: SyncRecoveryKeyFlows? { devices.coordinator.syncRecoveryKeys }

    // MARK: Values

    /// What the group shows beside the members. Whatever has no flow yet is not among the flows, and no button is drawn for it.
    var libraryValues: SyncLibraryValues {
        let connected: Set<SyncGroupFlow> = [.restore, .eraseLocalData, .remove, .leave, .startOver, .deleteLibrary]
        return SyncLibraryValues(flows: flows == nil ? connected : connected.union([.recoveryKey]), recoveryKey: currentRecoveryKey,
                                 offersRecoveryKey: offersRecoveryKey, removals: removals, departures: departures,
                                 undecidedCount: undecidedCount, oldLibrary: oldLibrary, question: question ?? oldLibraryQuestion)
    }

    /// The one that the last status has. After a statement that is a moment old.
    private var lastKey: SyncRecoveryKeyStatus? { if case .running(let status?) = state { status.recoveryKey } else { nil } }

    private var currentRecoveryKey: SyncCurrentRecoveryKey {
        guard case .running(let status?) = state else { return .unknown }
        guard let key = status.recoveryKey else {
            return status.followsChain ? .notSet : .unknown
        }
        return .set(SyncSetRecoveryKey(setter: key.setter, isInICloud: key.isInCloud,
                                       isSaved: !key.isUnsaved || isOnScreen(key.statement) || state == confirmedIn))
    }

    /// The open flow has set this one, and shows it or is about to.
    private func isOnScreen(_ statement: SyncDigest) -> Bool {
        guard let step = recoveryKeyStep, let flow = step.flow, !flow.hasEnded else { return false }
        return switch step.kind {
        case .offer, .offerAfterRemoving, .create: true
        case .replace(let old), .replaceRemoving(let old, _, _): statement != old
        case .remove: false
        }
    }

    /// Nil when there is no sheet, or nothing for it to show.
    var recoveryKeyStage: SyncRecoveryKeyStage? {
        guard let step = recoveryKeyStep, !step.isQuestion else { return nil }
        if step.isOvertaken { return .overtaken }
        // There is nothing left that a key could open.
        if isInNoLibrary { return step.flow?.phase == .showing ? .overtaken : nil }
        guard let flow = step.flow, flow.phase != .ended(.cancelled) else {
            return stands(step.kind) ? .offer : nil
        }
        switch flow.phase {
        case .working: return .working
        case .ready, .unfinished:
            guard let error = step.failure else { return .working }
            return SyncFailure(error).map(SyncRecoveryKeyStage.failed)
        case .showing:
            guard let key = flow.recoveryKey.flatMap({ try? BackupRecoveryKey(parsing: $0) }) else { return nil }
            return .key(SyncShownRecoveryKey(key: key, isConfirmed: flow.isConfirmed, failure: flow.failure.flatMap(SyncFailure.init)))
        case .ended: return nil
        }
    }

    /// Whether the sheet still offers a key.
    private func stands(_ kind: RecoveryKeyStep.Kind) -> Bool {
        switch kind {
        case .offer: return offersRecoveryKey
        case .offerAfterRemoving(let gone): return lastKey.map { $0.statement == gone } ?? true
        case .create, .replace, .remove, .replaceRemoving: return false
        }
    }

    /// There is one at a time.
    private var question: SyncQuestion? { keyQuestion ?? leaveQuestion ?? libraryQuestion ?? departureAnswer.map(SyncQuestion.init) }

    private var keyQuestion: SyncQuestion? {
        guard let step = recoveryKeyStep, step.isQuestion else { return nil }
        let isRunning = step.flow.map { !$0.hasEnded && step.failure == nil } ?? false
        return SyncQuestion(subject: .removeRecoveryKey, isRunning: isRunning, failure: step.failure.flatMap(SyncFailure.init))
    }

    // MARK: Opening and closing

    /// Whatever opens a sheet or a question asks this first. A question that is still open closes as with **Cancel**.
    func mayOpen() -> Bool {
        guard sheet == nil, joinSheet == nil, removeSheet == nil, recoveryKeyStage == nil, question?.isActing != true else { return false }
        guard restoreSheet == nil, oldLibraryQuestion?.isActing != true else { return false }
        closeRecoveryKey()
        cancelLeave()
        closeLibraryQuestion()
        (departureAnswer, oldLibraryAnswer) = (nil, nil)
        return true
    }

    /// **Done** of an Add that has founded the library goes on to the offer in the same sheet. **Close** before that does not.
    func finishAdd() {
        guard let sheet, sheet.founds, case .added? = addValues?.stage else { return closeSheet() }
        Task {
            // What was read last may be older than the library.
            await readToTheEnd()
            // Nor does a second press do anything.
            guard self.sheet === sheet else { return }
            if offersRecoveryKey { recoveryKeyStep = RecoveryKeyStep(.offer) }
            closeSheet()
        }
    }

    private func open(_ kind: RecoveryKeyStep.Kind) {
        guard mayOpen() else { return }
        recoveryKeyStep = RecoveryKeyStep(kind)
        switch kind {
        case .create, .replace: proceed()
        // The person answers first.
        case .offer, .offerAfterRemoving, .remove, .replaceRemoving: break
        }
    }

    /// In the sheet of the Remove, which goes on to this one.
    func offerRecoveryKeyAfterRemoving() { recoveryKeyStep = RecoveryKeyStep(.offerAfterRemoving(lastKey?.statement)) }

    /// In the sheet of the restore, which goes on with this one.
    func offerRecoveryKeyAfterRestoring() { if offersRecoveryKey { recoveryKeyStep = RecoveryKeyStep(.offer) } }

    /// `statement` had set the key that the person saw.
    func replaceRecoveryKey(_ statement: SyncDigest, removing mac: SyncDigest, exposure: SyncStatement.Exposure) {
        recoveryKeyStep = RecoveryKeyStep(.replaceRemoving(statement, mac, exposure))
        proceed()
    }

    /// **Close**, **Cancel**, and the end of the page or of the management session. A flow that has not ended would keep every
    /// later one from beginning. If its new key is on the chain, the group says that it was not saved.
    func closeRecoveryKey() {
        guard let step = recoveryKeyStep else { return }
        recoveryKeyStep = nil
        step.flow?.end()
        step.call?.cancel()
        readAgain()
    }

    /// After every change: what has nothing to show any more closes. While the sheet of a Remove is open, that one decides.
    func settleRecoveryKey() {
        settleRemoveSheet()
        guard removeSheet == nil, let step = recoveryKeyStep else { return }
        if isInNoLibrary, !step.isQuestion, step.flow?.phase == .showing {
            step.isOvertaken = true
            step.flow?.end()
        }
        if !(step.isQuestion ? isAsked(step) : recoveryKeyStage != nil) { closeRecoveryKey() }
    }

    /// After a cancelled authentication the question is there again. It goes with its row, as when sync stops.
    private func isAsked(_ step: RecoveryKeyStep) -> Bool {
        switch step.flow?.phase {
        case .showing, .ended(.done), .ended(.noLongerApplies), .ended(.closed): return false
        case nil, .ready, .working, .unfinished, .ended(.cancelled): break
        }
        if let error = step.failure, SyncFailure(error) == nil { return false }
        return hasOpenQuestion
    }

    /// Whether the question that the person has opened still has its row.
    var hasOpenQuestion: Bool { window.map { SyncSettingsPresentation(values(in: $0)).hasOpenQuestion } ?? false }

    // MARK: Steps

    /// The buttons of the group that `SyncSettingsValues.library` adds. The page itself has **Erase Local Data…**.
    func perform(_ action: SyncGroupAction) {
        let key = lastKey?.statement
        switch action {
        case .createRecoveryKey: open(.create)
        case .replaceRecoveryKey: if let key { open(.replace(key)) }
        case .removeRecoveryKey: if let key { open(.remove(key)) }
        case .declineRecoveryKey: Task { await declineRecoveryKey() }
        case .startOver: askToStartOver()
        case .deleteLibrary: askToDeleteLibrary()
        case .cancel: if keyQuestion != nil { closeRecoveryKey() } else if libraryQuestion != nil { closeLibraryQuestion() } else { cancelLeave() }
        case .confirm: if keyQuestion != nil { proceed() } else if libraryQuestion != nil { confirmLibraryQuestion() } else { confirmLeave() }
        case .remove(let mac): removeMac(mac)
        case .leave: leaveSync()
        case .leaveAnyway: leaveWithoutUnsent()
        case .leaveHereOnly: endSyncHere()
        case .answerDeparture(let mac, let exposure): answerDeparture(mac, exposure)
        case .restore: restoreFromICloud()
        case .keepOldLibrary: Task { await keepOldLibrary() }
        case .deleteOldLibrary: deleteOldLibrary()
        case .eraseLocalData: break
        }
    }

    var recoveryKeyActions: SyncRecoveryKeyActions {
        SyncRecoveryKeyActions(
            create: { self.proceed() },
            later: { Task { await self.declineRecoveryKey() } },
            tryAgain: { self.proceed() },
            copy: { self.recoveryKeyStep?.flow?.copyRecoveryKey() },
            type: { self.type($0) },
            done: { Task { await self.confirmRecoveryKey() } },
            close: { self.closeRemoveSheet() })
    }

    /// **Create…** in the offer, **Try Again** and the answer of the question: one press, one run. What the person has consented
    /// to goes on, and otherwise they are asked again.
    private func proceed() {
        guard let step = recoveryKeyStep, step.call == nil else { return }
        guard hasSession() else { return }
        if step.flow?.hasEnded ?? true { step.flow = change(for: step.kind).flatMap { flows?.begin($0) } }
        guard let flow = step.flow else { return closeRecoveryKey() }
        step.call = Task {
            await flow.proceed()
            step.call = nil
            // Whatever has become of it, the append may have read more of the chain than the last status knows.
            sync.readStatusAgain()
            settleRecoveryKey()
            readAgain()
        }
    }

    private func change(for kind: RecoveryKeyStep.Kind) -> SyncRecoveryKeyChange? {
        switch kind {
        case .offer, .offerAfterRemoving, .create: .create(in: sync.vault)
        case .replace(let statement): .replace(statement, in: sync.vault)
        case .remove(let statement): .remove(statement, in: sync.vault)
        case .replaceRemoving(let statement, let mac, let exposure):
            devices.coordinator.syncRemoval?.replacing(statement, removing: mac, exposure: exposure)
        }
    }

    /// **Later**, in the sheet and in the group. The person can still create one.
    func declineRecoveryKey() async {
        if recoveryKeyStage == .offer { closeRecoveryKey() }
        await act(.declineRecoveryKey) { [vault = sync.vault] in
            try await Self.offMain { try vault.endSyncRecoveryKeyOffer() }
            // The old library may have waited for this answer.
            sync.readStatusAgain()
        }
    }

    /// Typing keeps the session open.
    private func type(_ lastGroup: String) {
        guard let flow = recoveryKeyStep?.flow, flow.phase == .showing else { return }
        flow.confirmation = lastGroup
        flow.noteActivity()
    }

    /// **Done**, once the last group is typed.
    func confirmRecoveryKey() async {
        guard let step = recoveryKeyStep, let flow = step.flow, flow.phase == .showing, !isInNoLibrary else { return }
        await flow.confirm()
        if flow.phase == .ended(.noLongerApplies) || isInNoLibrary { step.isOvertaken = true }
        // Until the next status, the last one still says that nobody has saved it.
        if flow.phase == .ended(.done) { confirmedIn = state }
        settleRecoveryKey()
        readAgain()
    }
}

private extension SyncQuestion {
    init(_ answer: SyncSettingsViewModel.DepartureAnswer) {
        self.init(subject: answer.subject, isRunning: answer.isRunning, failure: answer.failure)
    }
}

private extension SyncRecoveryKeyFlow {
    var hasEnded: Bool { if case .ended = phase { true } else { false } }
}
