import AskKeyDevices
import AskKeyVault
import Foundation

/// **Remove…** of a Mac (credential-sync spec → Removal, leaving, erase and reset). The sheet asks for what the person decides
/// and then shows where `SyncRemoval` stands, which goes on without it. With **Replace…** it shows where the flow of the
/// recovery key stands, and ends that one with itself.
extension SyncSettingsViewModel {
    @Observable
    @MainActor
    final class RemoveSheet {
        enum Step {
            case asking, confirming, removing
        }

        let target: SyncDigest
        let mac: String
        fileprivate(set) var step = Step.asking
        /// Nil until it has returned.
        fileprivate(set) var review: SyncRemovalReview?
        fileprivate(set) var choice = SyncRecoveryKeyChoice.keep
        /// The review is another one than the person has confirmed.
        fileprivate(set) var isChanged = false
        fileprivate(set) var failure: SyncFailure?
        fileprivate var exposure = SyncStatement.Exposure.replacedOrReset
        /// Awaits the review, or the person's consent. Its cancellation closes the system's prompt.
        fileprivate var call: Task<Void, Never>?

        fileprivate init(_ target: SyncDigest, _ mac: String) { (self.target, self.mac) = (target, mac) }
    }

    private var removal: SyncRemoval? { devices.coordinator.syncRemoval }

    // MARK: Values

    /// Where each Remove stands, for the row of its Mac.
    var removals: [SyncDigest: SyncRemovalProgress] {
        (removal?.states ?? [:]).compactMapValues { state in
            switch state {
            case .running: .running
            case .failed(let obstacle): SyncFailure(obstacle).map(SyncRemovalProgress.failed)
            case .removedWithoutNewKey: nil
            }
        }
    }

    /// Nil when there is no sheet.
    var removeValues: SyncRemoveValues? {
        guard let sheet = removeSheet else { return nil }
        let review = sheet.review
        var values = SyncRemoveValues(mac: review?.target.name ?? sheet.mac, stage: stage(of: sheet))
        (values.isReviewed, values.added) = (review != nil, review?.added.map(\.name) ?? [])
        values.recoveryKey = switch review?.recoveryKey {
        case nil, .notSet: .none
        case .goes: .setByThatMac
        // One that opens nothing for the Mac that stays alone.
        case .stays: review?.lastMember == .withoutRecoveryKey ? .none : .setByAnother
        }
        (values.leavesOneMember, values.canReplaceKey) = (review?.lastMember != nil, devices.coordinator.syncRecoveryKeys != nil)
        (values.choice, values.isChanged, values.failure) = (sheet.choice, sheet.isChanged, sheet.failure)
        values.isAuthenticating = sheet.step == .confirming && sheet.call != nil
        return values
    }

    private func stage(of sheet: RemoveSheet) -> SyncRemoveValues.Stage {
        switch sheet.step {
        case .asking: return .asking
        case .confirming: return .confirming
        case .removing:
            // While the new key is on its way, the sheet is about the Mac.
            guard let stage = recoveryKeyStage, stage != .working else { return .removing }
            return .recoveryKey(stage)
        }
    }

    var removeActions: SyncRemoveActions {
        SyncRemoveActions(
            answer: { self.answerRemoval(isLost: $0) },
            back: { self.returnToTheQuestion() },
            choose: { self.choose($0) },
            remove: { self.confirmRemoval() },
            cancel: { self.cancelRemoval() },
            close: { self.closeRemoveSheet() },
            recoveryKey: recoveryKeyActions)
    }

    // MARK: Opening and closing

    func removeMac(_ target: SyncDigest) {
        guard let removal, mayOpen() else { return }
        removal.dismiss(target)
        let sheet = RemoveSheet(target, members?.entries.first { $0.admission == target }?.name ?? "Mac")
        removeSheet = sheet
        review(sheet)
    }

    private func review(_ sheet: RemoveSheet) {
        guard let removal else { return }
        sheet.call = Task {
            do { sheet.review = try await removal.review(sheet.target) } catch { fail(sheet, error) }
            sheet.call = nil
        }
    }

    /// Whether the Remove would still do what the person has read. Otherwise the sheet has the new review.
    private func isUnchanged(_ sheet: RemoveSheet) async throws -> Bool {
        guard let review = try await removal?.review(sheet.target), removeSheet === sheet else { return false }
        if review == sheet.review { return true }
        // What they chose was about the key that was set then.
        if review.recoveryKey != sheet.review?.recoveryKey { sheet.choice = .keep }
        (sheet.review, sheet.isChanged) = (review, true)
        return false
    }

    /// Ends nothing but a system prompt and a flow for the recovery key.
    func closeRemoveSheet() {
        removeSheet?.call?.cancel()
        removeSheet = nil
        closeRecoveryKey()
    }

    /// **Cancel**. Once the person has consented it comes too late, and the sheet shows the Remove. A new key can still be
    /// called off, and the Remove with it.
    private func cancelRemoval() {
        if removeSheet?.step == .removing, recoveryKeyStep == nil { return }
        closeRemoveSheet()
    }

    /// What the group says itself closes the sheet, and so does a Mac that is no member any more.
    private func fail(_ sheet: RemoveSheet, _ error: any Error) {
        guard removeSheet === sheet else { return }
        sheet.failure = SyncFailure(error)
        if sheet.failure == nil { closeRemoveSheet() }
    }

    // MARK: Steps

    private func answerRemoval(isLost: Bool) {
        guard let sheet = removeSheet, sheet.step == .asking, sheet.review != nil else { return }
        (sheet.exposure, sheet.step) = (isLost ? .lostOrOutOfControl : .replacedOrReset, .confirming)
    }

    private func returnToTheQuestion() {
        guard let sheet = removeSheet, sheet.step == .confirming, sheet.call == nil else { return }
        // A failure at the question says that no Remove can begin.
        (sheet.step, sheet.isChanged, sheet.failure) = (.asking, false, nil)
    }

    private func choose(_ choice: SyncRecoveryKeyChoice) {
        guard let sheet = removeSheet, sheet.step == .confirming, sheet.call == nil else { return }
        sheet.choice = choice
    }

    /// Nobody is asked to consent to something else than they have read.
    private func confirmRemoval() {
        guard let sheet = removeSheet, sheet.step == .confirming, sheet.call == nil, let removal else { return }
        guard hasSession() else { return }
        (sheet.isChanged, sheet.failure) = (false, nil)
        sheet.call = Task {
            do {
                if try await isUnchanged(sheet), let values = removeValues {
                    var key: SyncDigest?
                    if case .stays(let statement)? = sheet.review?.recoveryKey, values.recoveryKey == .setByAnother { key = statement }
                    if values.replacesKey, let key {
                        (sheet.step, sheet.call) = (.removing, nil)
                        return replaceRecoveryKey(key, removing: sheet.target, exposure: sheet.exposure)
                    }
                    try await removal.remove(sheet.target, exposure: sheet.exposure, clearing: sheet.choice == .clear ? key : nil)
                    sheet.step = .removing
                }
            } catch { fail(sheet, error) }
            sheet.call = nil
            settleRemoveSheet()
        }
    }

    // MARK: Where the Remove stands

    /// After every change. What became of a new key is told only in the sheet that it was to be shown in.
    func settleRemoveSheet() {
        guard let removal else { return }
        for case (let target, .removedWithoutNewKey) in removal.states where target != removeSheet?.target { removal.dismiss(target) }
        guard let sheet = removeSheet else { return }
        // This Mac may be the one that was removed. A new key has its own screens.
        if isInNoLibrary, recoveryKeyStep?.flow?.phase != .showing { return closeRemoveSheet() }
        guard sheet.step == .removing else { return }
        if let step = recoveryKeyStep {
            settle(sheet, with: step)
            return
        }
        switch removal.states[sheet.target] {
        case .running: break
        case .failed(let obstacle):
            removal.dismiss(sheet.target)
            sheet.step = .confirming
            fail(sheet, obstacle)
        case .removedWithoutNewKey(let isKeySet):
            removal.dismiss(sheet.target)
            end(sheet, offersKey: !isKeySet)
        // It is off the list, or nobody can say so any more.
        case nil:
            guard case .running = state else { return closeRemoveSheet() }
            guard sheet.call == nil else { return }
            sheet.call = Task {
                let offersKey = await hasLostItsKey(to: sheet)
                if removeSheet === sheet { end(sheet, offersKey: offersKey) }
            }
        }
    }

    /// The Remove has cleared the recovery key without the person's choice, and nobody has set another one since. What they had
    /// read may be older.
    private func hasLostItsKey(to sheet: RemoveSheet) async -> Bool {
        guard sheet.choice != .clear, let chain = await sync.running?.coordinator.pass?.chain, chain.state.recoveryKey == nil,
              case .remove(_, _, _, _, .clear)? = chain.path.last(where: { $0.removes(sheet.target) })?.body else { return false }
        return true
    }

    /// The Mac is removed. A key that went with it is worth a new one.
    private func end(_ sheet: RemoveSheet, offersKey: Bool) {
        if offersKey { offerRecoveryKeyAfterRemoving() }
        removeSheet = nil
    }

    /// The flow of the new key removes the Mac with it, until it lets go of the key.
    private func settle(_ sheet: RemoveSheet, with step: RecoveryKeyStep) {
        switch step.flow?.phase {
        // The key has its own screens.
        case .showing: removeSheet = nil
        case .ended(.cancelled): takeBack(sheet, DeviceIdentityError.authenticationCancelled)
        case .ready where step.failure.flatMap(SyncFailure.init) == .authenticationFailed:
            takeBack(sheet, DeviceIdentityError.authenticationFailed)
        case .ready, .unfinished:
            if let failure = step.failure, SyncFailure(failure) == nil { closeRemoveSheet() }
        case .ended(.noLongerApplies):
            closeRecoveryKey()
            sheet.choice = .keep
            if removal?.states[sheet.target] != nil { return settleRemoveSheet() }
            // Nobody was asked yet, so nothing is removed. The person reads once more what it would do.
            sheet.step = .confirming
            sheet.call = Task {
                do { _ = try await isUnchanged(sheet) } catch { fail(sheet, error) }
                sheet.call = nil
            }
        case nil, .ended(.done), .ended(.closed): closeRemoveSheet()
        case .working: break
        }
    }

    private func takeBack(_ sheet: RemoveSheet, _ error: any Error) {
        closeRecoveryKey()
        sheet.step = .confirming
        fail(sheet, error)
    }
}
