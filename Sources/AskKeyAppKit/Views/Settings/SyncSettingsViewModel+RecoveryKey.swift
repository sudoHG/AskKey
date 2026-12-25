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
            case create
            /// With the statement of the key that was on screen.
            case replace(SyncDigest), remove(SyncDigest)
        }

        let kind: Kind
        var isQuestion: Bool { if case .remove = kind { true } else { false } }
        fileprivate(set) var flow: SyncRecoveryKeyFlow?
        /// Another Mac's change is news only once the key was on screen.
        fileprivate var hasShownKey = false
        /// Awaits the flow. Its cancellation closes the system's prompt.
        fileprivate var call: Task<Void, Never>?

        fileprivate init(_ kind: Kind) { self.kind = kind }

        /// Why the flow waits for the person. Nil while it does not, and from the press on that lets it go on.
        fileprivate var failure: (any Error)? {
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
        SyncLibraryValues(flows: flows == nil ? [.eraseLocalData] : [.eraseLocalData, .recoveryKey], recoveryKey: currentRecoveryKey,
                          offersRecoveryKey: offersRecoveryKey, question: question)
    }

    private var currentRecoveryKey: SyncCurrentRecoveryKey {
        guard case .running(let status?) = state else { return .unknown }
        guard let key = status.recoveryKey else {
            // Before the chain was followed, nobody knows of one.
            return status.hasFetched || status.fetchFailure != nil ? .notSet : .unknown
        }
        return .set(SyncSetRecoveryKey(setter: key.setter, isInICloud: key.isInCloud,
                                       isSaved: !key.isUnsaved || isOnScreen(key.statement) || state == confirmedIn))
    }

    /// The open flow has set this one, and shows it or is about to.
    private func isOnScreen(_ statement: SyncDigest) -> Bool {
        guard let step = recoveryKeyStep, let flow = step.flow, !flow.hasEnded else { return false }
        return switch step.kind {
        case .offer, .create: true
        case .replace(let old): statement != old
        case .remove: false
        }
    }

    /// Nil when there is no sheet, or nothing for it to show.
    var recoveryKeyStage: SyncRecoveryKeyStage? {
        guard let step = recoveryKeyStep, !step.isQuestion else { return nil }
        guard let flow = step.flow, flow.phase != .ended(.cancelled) else {
            return step.kind == .offer && offersRecoveryKey ? .offer : nil
        }
        switch flow.phase {
        case .working: return .working
        case .ready, .unfinished:
            guard let error = step.failure else { return .working }
            return SyncFailure(error).map(SyncRecoveryKeyStage.failed)
        case .showing:
            guard let key = flow.recoveryKey.flatMap({ try? BackupRecoveryKey(parsing: $0) }) else { return nil }
            return .key(SyncShownRecoveryKey(key: key, isConfirmed: flow.isConfirmed, failure: flow.failure.flatMap(SyncFailure.init)))
        case .ended(let end): return end == .noLongerApplies && step.hasShownKey ? .overtaken : nil
        }
    }

    private var question: SyncQuestion? {
        guard let step = recoveryKeyStep, step.isQuestion else { return nil }
        let isRunning = step.flow.map { !$0.hasEnded && step.failure == nil } ?? false
        return SyncQuestion(subject: .removeRecoveryKey, isRunning: isRunning, failure: step.failure.flatMap(SyncFailure.init))
    }

    // MARK: Opening and closing

    /// Whatever opens a sheet or a question asks this first. A question that is still open closes as with **Cancel**.
    func mayOpen() -> Bool {
        guard sheet == nil, joinSheet == nil, recoveryKeyStage == nil, question?.isActing != true else { return false }
        closeRecoveryKey()
        return true
    }

    /// **Done** of an Add that has founded the library goes on to the offer in the same sheet. **Close** before that does not.
    func finishAdd() {
        if case .added? = addValues?.stage, sheet?.founds == true, offersRecoveryKey { recoveryKeyStep = RecoveryKeyStep(.offer) }
        closeSheet()
    }

    private func open(_ kind: RecoveryKeyStep.Kind) {
        guard mayOpen() else { return }
        recoveryKeyStep = RecoveryKeyStep(kind)
        switch kind {
        case .create, .replace: proceed()
        // The person answers first.
        case .offer, .remove: break
        }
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

    /// After every change: what has nothing to show any more closes.
    func settleRecoveryKey() {
        guard let step = recoveryKeyStep else { return }
        if !(step.isQuestion ? isAsked(step) : recoveryKeyStage != nil) { closeRecoveryKey() }
    }

    /// After a cancelled authentication the question is there again. It goes with its row, as when sync stops.
    private func isAsked(_ step: RecoveryKeyStep) -> Bool {
        switch step.flow?.phase {
        case .showing, .ended(.done), .ended(.noLongerApplies), .ended(.closed): return false
        case nil, .ready, .working, .unfinished, .ended(.cancelled): break
        }
        if let error = step.failure, SyncFailure(error) == nil { return false }
        return window.map { SyncSettingsPresentation(values(in: $0)).hasOpenQuestion } ?? false
    }

    // MARK: Steps

    /// The buttons of the group that `SyncSettingsValues.library` adds. The page itself has **Erase Local Data…**.
    func perform(_ action: SyncGroupAction) {
        let key: SyncDigest? = if case .running(let status?) = state { status.recoveryKey?.statement } else { nil }
        switch action {
        case .createRecoveryKey: open(.create)
        case .replaceRecoveryKey: if let key { open(.replace(key)) }
        case .removeRecoveryKey: if let key { open(.remove(key)) }
        case .declineRecoveryKey: Task { await declineRecoveryKey() }
        case .cancel: if question != nil { closeRecoveryKey() }
        case .confirm: if question != nil { proceed() }
        case .restore, .eraseLocalData, .remove, .startOver, .deleteLibrary, .leave, .leaveAnyway, .leaveHereOnly, .answerDeparture,
             .keepOldLibrary, .deleteOldLibrary: break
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
            close: { self.closeRecoveryKey() })
    }

    /// **Create…** in the offer, **Try Again** and the answer of the question: one press, one run. What the person has consented
    /// to goes on, and otherwise they are asked again.
    private func proceed() {
        guard let step = recoveryKeyStep, step.call == nil else { return }
        guard hasSession() else { return closeRecoveryKey() }
        if step.flow?.hasEnded ?? true { step.flow = flows?.begin(change(for: step.kind)) }
        guard let flow = step.flow else { return closeRecoveryKey() }
        step.call = Task {
            await flow.proceed()
            step.call = nil
            settleRecoveryKey()
            readAgain()
        }
    }

    private func change(for kind: RecoveryKeyStep.Kind) -> SyncRecoveryKeyChange {
        switch kind {
        case .offer, .create: .create(in: sync.vault)
        case .replace(let statement): .replace(statement, in: sync.vault)
        case .remove(let statement): .remove(statement, in: sync.vault)
        }
    }

    /// **Later**, in the sheet and in the group. The person can still create one.
    func declineRecoveryKey() async {
        if recoveryKeyStage == .offer { closeRecoveryKey() }
        await act(.declineRecoveryKey) { [vault = sync.vault] in try await Self.offMain { try vault.endSyncRecoveryKeyOffer() } }
    }

    /// Typing keeps the session open.
    private func type(_ lastGroup: String) {
        guard let flow = recoveryKeyStep?.flow, flow.phase == .showing else { return }
        flow.confirmation = lastGroup
        flow.noteActivity()
    }

    /// **Done**, once the last group is typed.
    func confirmRecoveryKey() async {
        guard let step = recoveryKeyStep, let flow = step.flow, flow.phase == .showing else { return }
        step.hasShownKey = true
        await flow.confirm()
        // Until the next status, the last one still says that nobody has saved it.
        if flow.phase == .ended(.done) { confirmedIn = state }
        settleRecoveryKey()
        readAgain()
    }
}

private extension SyncRecoveryKeyFlow {
    var hasEnded: Bool { if case .ended = phase { true } else { false } }
}
