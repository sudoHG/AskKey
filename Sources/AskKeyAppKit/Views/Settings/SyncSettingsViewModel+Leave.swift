import AskKeyDevices
import AskKeyVault
import Foundation

/// **Leave Sync…**, and the question about a Mac that left (credential-sync spec → Removal, leaving, erase and reset). Once the
/// person is authenticated, the question of a Leave shows where `SyncLeaving` stands, also on a page that opens later.
extension SyncSettingsViewModel {
    /// What the person has pressed for a Leave.
    @Observable
    @MainActor
    final class LeaveStep {
        /// Awaits the system authentication. Its cancellation closes the prompt.
        fileprivate(set) var call: Task<Void, Never>?
        fileprivate(set) var failure: SyncFailure?
        /// What it said when the person chose to leave anyway.
        fileprivate(set) var unsent: SyncLeaveStep?
        fileprivate(set) var isEndingHere = false
    }

    struct DepartureAnswer {
        let subject: SyncQuestion.Subject
        var isRunning = true
        var failure: SyncFailure?
    }

    private var leaving: SyncLeaving? { devices.coordinator.syncLeaving }
    var leavingState: SyncLeavingState { leaving?.state ?? .idle }

    // MARK: Values

    var leaveQuestion: SyncQuestion? {
        func question(_ step: SyncLeaveStep, isRunning: Bool, _ failure: SyncFailure? = nil) -> SyncQuestion {
            SyncQuestion(subject: .leave(step), isRunning: isRunning, failure: failure)
        }
        switch leavingState {
        case .idle: return leaveStep.map { question(.asked, isRunning: $0.call != nil, $0.failure) }
        case .leaving: return question(leaveStep?.unsent ?? .asked, isRunning: true)
        case .sending(let unconfirmed):
            if let unsent = leaveStep?.unsent { return question(unsent, isRunning: true) }
            return unconfirmed.isEmpty ? question(.asked, isRunning: true) : question(unsent(unconfirmed), isRunning: false)
        case .stopped(let obstacle): return question(.failed, isRunning: leaveStep?.isEndingHere == true, SyncFailure(obstacle))
        case .left, .endedOnThisMac: return nil
        }
    }

    private func unsent(_ unconfirmed: SyncUnconfirmed) -> SyncLeaveStep {
        let ids = Set(unconfirmed.credentials)
        let names = window.map { $0.credentials + $0.recycledCredentials }?.filter { ids.contains($0.id) }.map(\.name) ?? []
        return .unsent(SyncNotSyncedCredential.sorted(names), count: unconfirmed.count + unconfirmed.unreadableCount)
    }

    // MARK: Opening and closing

    func leaveSync() {
        guard leaving != nil, mayOpen() else { return }
        leaveStep = LeaveStep()
    }

    /// **Cancel**, the end of the management session, and whatever else opens. What CloudKit has by then counts all the same.
    func cancelLeave() {
        guard leaveStep != nil || leavingState != .idle else { return }
        leaveStep?.call?.cancel()
        leaveStep = nil
        leaving?.cancel()
        leaving?.dismiss()
    }

    /// The end of the page. What the person was asked ends with it, and what they have answered goes on.
    func leaveTheLeave() {
        switch leavingState {
        case .leaving where leaving?.isAskingAgain == true: cancelLeave()
        case .leaving: break
        case .sending(let unconfirmed) where unconfirmed.isEmpty || leaveStep?.unsent != nil: break
        case .stopped where leaveStep?.isEndingHere == true: break
        case .idle, .sending, .stopped, .left, .endedOnThisMac: cancelLeave()
        }
    }

    /// After every change. `before` is what `SyncLeaving` said last in this visit.
    func settleLeave(after before: SyncLeavingState?) {
        // The group says which Mac did it.
        if state == .ended(.removed) { return cancelLeave() }
        switch leavingState {
        case .left, .endedOnThisMac: cancelLeave()
        case .idle:
            // An attempt has ended without a Leave, or the question has lost its row.
            if let before, before != .idle { leaveStep = nil }
            if let leaveStep, leaveStep.call == nil, !hasOpenQuestion { self.leaveStep = nil }
        case .sending, .leaving: break
        case .stopped(let obstacle):
            leaveStep?.unsent = nil
            // The group says it, or there is nothing to leave any more.
            if SyncFailure(obstacle) == nil || !hasOpenQuestion { cancelLeave() }
        }
    }

    // MARK: Steps

    /// **Leave**, and **Try Again** of one that did not get through.
    func confirmLeave() {
        guard hasSession(), let leaving else { return }
        if case .stopped = leaving.state { return leaving.tryAgain() }
        guard let step = leaveStep, step.call == nil, leaving.state == .idle else { return }
        step.failure = nil
        step.call = Task {
            do {
                try await leaving.begin()
                // It ended at once.
                if leaveStep === step, leaving.state == .idle { leaveStep = nil }
            } catch {
                step.failure = SyncFailure(error)
                if leaveStep === step, step.failure == nil { leaveStep = nil }
            }
            step.call = nil
            readAgain()
        }
    }

    /// **Leave Anyway**, without what CloudKit has not confirmed.
    func leaveWithoutUnsent() {
        guard case .leave(let unsent)? = leaveQuestion?.subject, case .sending = leavingState, leaveStep?.unsent == nil, hasSession() else { return }
        let step = leaveStep ?? LeaveStep()
        step.unsent = unsent
        leaveStep = step
        leaving?.leaveWithoutUnsent()
    }

    /// **Leave Anyway** of one that did not get through: sync ends on this Mac only.
    func endSyncHere() {
        guard let leaving, case .stopped = leaving.state, leaveStep?.isEndingHere != true, hasSession() else { return }
        let step = leaveStep ?? LeaveStep()
        step.isEndingHere = true
        leaveStep = step
        Task {
            await leaving.endOnThisMac()
            step.isEndingHere = false
            readAgain()
        }
    }

    // MARK: A Mac that left

    /// Nobody is authenticated for it: it decides only what this Mac shows.
    func answerDeparture(_ admission: SyncDigest, _ exposure: SyncStatement.Exposure) {
        guard mayOpen(), hasSession() else { return }
        let subject = SyncQuestion.Subject.departure(admission, exposure)
        // The page may have closed since, and the person have answered about another Mac.
        var isCurrent: Bool { departureAnswer?.subject == subject }
        departureAnswer = DepartureAnswer(subject: subject)
        Task { [vault = sync.vault] in
            do {
                try await Self.offMain { try vault.answerSyncDeparture(admission: admission, exposure: exposure) }
                // Credentials to Change goes by the answer. The question stands until the next read.
                await window?.syncDecisions.refreshed()
                await readToTheEnd()
                if isCurrent { departureAnswer = nil }
            } catch where isCurrent {
                departureAnswer?.isRunning = false
                departureAnswer?.failure = SyncFailure(error) ?? .other
            } catch {}
        }
    }
}
