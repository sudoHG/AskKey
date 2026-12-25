import AskKeyDevices
import AskKeyVault
import Foundation

/// **Join a Synced Library** and **Review the Merge** (credential-sync spec → Joining and the merge plan). The sheet shows its own
/// pairing until this Mac has confirmed, then where `SyncEnrollmentJoin` stands, and closes when that is nothing the sheet has a
/// screen for.
extension SyncSettingsViewModel {
    /// One sheet, from its button until it closes. What a call brings late reaches its own sheet and never the next one.
    @Observable
    @MainActor
    final class JoinSheet {
        fileprivate enum Step {
            case link(SyncLinkProblem?)
            /// From **Continue** on, until nothing came of it.
            case joining
            case refused(SyncStartRefusal)
            /// Opened at the plan, with no pairing of its own.
            case reviewing
        }

        fileprivate var step = Step.link(nil)
        fileprivate var feedback: SyncSheetFeedback?
        /// The plan that the last **Merge** was for, and with it `feedback`.
        @ObservationIgnored fileprivate var merged: SyncMergeDigests?
        /// The screen with the codes, while the person confirms right after the last one.
        fileprivate var codes: SyncEnrollmentPhase?
        /// The flow has said where the join stands, so its silence means from now on that the join has ended.
        fileprivate var hasBegun = false
        /// The pairing of an earlier sheet, which the flow keeps after its end.
        @ObservationIgnored fileprivate var earlier: SyncEnrollmentPairing?
        /// **Continue**, which may first settle an earlier join.
        @ObservationIgnored fileprivate var call: Task<Void, Never>?
        /// A code is being checked, or the confirmation asked for.
        @ObservationIgnored fileprivate var isAsking = false

        fileprivate init(after earlier: SyncEnrollmentPairing?) { self.earlier = earlier }

        fileprivate init(reviewing earlier: SyncEnrollmentPairing?) { (self.earlier, step, hasBegun) = (earlier, .reviewing, true) }
    }

    // MARK: Values

    /// Nil when there is no sheet, or nothing for it to show.
    var joinValues: SyncJoinValues? {
        guard let joinSheet, let stage = stage(of: joinSheet) else { return nil }
        var values = SyncJoinValues(stage: stage, usesAllowRemote: usesAllowRemote, feedback: joinSheet.feedback)
        switch stage {
        case .waiting, .plan:
            let obstacle = join.state?.obstacle
            values.stop = obstacle.flatMap(SyncStop.init)
            // It stops nothing: the person can try the plan again.
            if obstacle == .mergeFailed { values.feedback = values.feedback ?? .failed }
        case .link, .connecting, .refused, .pairing, .joined, .declined: break
        }
        return values
    }

    private func pairing(of sheet: JoinSheet) -> SyncEnrollmentPairing? {
        join.pairing === sheet.earlier ? nil : join.pairing
    }

    private func stage(of sheet: JoinSheet) -> SyncJoinValues.Stage? {
        switch sheet.step {
        case .link(let problem): return .link(problem)
        case .refused(let refusal): return .refused(refusal)
        case .joining:
            guard let phase = pairing(of: sheet)?.phase else { return .connecting }
            switch phase {
            case .confirmed: break
            case .memberCodeAccepted: return .pairing(sheet.codes ?? phase)
            default: return .pairing(phase)
            }
        case .reviewing: break
        }
        if let state = join.state { return SyncJoinValues.Stage(state) }
        // It has not begun yet, or how it ended is still being read.
        guard sheet.hasBegun, let members, !members.isJoining else { return .waiting(.add) }
        return members.declinedBy.map(SyncJoinValues.Stage.declined(by:))
    }

    /// Which plan there is now.
    var currentPlan: SyncMergeDigests? { if case .plan(let plan, _)? = join.state?.step { plan.digests } else { nil } }

    /// They are made together with the values that are drawn, so **Merge** is for the plan that the person sees.
    var joinActions: SyncJoinActions {
        let shown = currentPlan
        return SyncJoinActions(
            open: { self.open($0) },
            enter: { code in Task { await self.enterMemberCode(code) } },
            confirm: { Task { await self.confirmJoin() } },
            setAllowRemote: { self.usesAllowRemote = $0 },
            merge: {
                let allowRemote = self.usesAllowRemote
                Task { await self.merge(shown, allowRemote: allowRemote) }
            },
            cancel: { self.leaveJoinSheet() },
            close: { Task { await self.closeJoinSheet() } })
    }

    // MARK: Opening and closing

    func joinLibrary() {
        guard mayOpen() else { return }
        wantsToJoin = false
        joinSheet = JoinSheet(after: join.pairing)
        noteActivity()
    }

    /// **Review the Merge…**
    func reviewMerge() {
        guard mayOpen() else { return }
        joinSheet = JoinSheet(reviewing: join.pairing)
        noteActivity()
    }

    /// The person fetches the link from the other Mac, which takes a while, and nothing here authenticates before they confirm.
    private func noteActivity() {
        window?.renewBackupActivity()
        try? sync.vault.renewManagementSession()
    }

    /// **Close** ends nothing. What the sheet has said is not said again in the group.
    func closeJoinSheet() async {
        let stage = joinValues?.stage
        joinSheet = nil
        join.dismiss()
        if case .declined? = stage { await dismiss(.declined) }
    }

    /// **Cancel**, or the end of the page or of the management session. Only a pairing ends with it, so once this Mac has
    /// confirmed this cancels nothing, whichever came first.
    func leaveJoinSheet() {
        guard let sheet = joinSheet else { return }
        let pairing = pairing(of: sheet)
        sheet.call?.cancel()
        joinSheet = nil
        join.dismiss()
        Task { await pairing?.cancel() }
    }

    /// After every change: the sheet closes if it has nothing to show. What is set here is followed, so it is set once.
    func settleJoinSheet(at stage: SyncJoinValues.Stage?, _ state: SyncJoinState?) {
        guard let sheet = joinSheet else { return }
        switch stage {
        case nil: joinSheet = nil
        case .waiting?, .plan?:
            if state != nil, !sheet.hasBegun { sheet.hasBegun = true }
            // What was said of another plan, or while the codes were on screen.
            let plan = currentPlan
            if sheet.feedback != nil, plan == nil || sheet.merged != plan { sheet.feedback = nil }
        default: break
        }
    }

    // MARK: Steps

    /// **Continue**.
    func open(_ link: String) {
        guard let sheet = joinSheet, case .link = sheet.step else { return }
        (sheet.earlier, sheet.step) = (join.pairing, .joining)
        noteActivity()
        sheet.call = Task {
            do { try await join.join(linkText: link) } catch {
                switch error {
                case PairingQRPayloadError.expired: sheet.step = .link(.expired)
                case is PairingQRPayloadError: sheet.step = .link(.notALink)
                default:
                    // What ended the session has a screen of its own.
                    if case .ended? = pairing(of: sheet)?.phase { return }
                    sheet.step = .refused(SyncStartRefusal(SyncEnrollmentMember.Obstacle(error)))
                }
            }
        }
    }

    /// The code that the other Mac shows. Once it is accepted the person confirms, and the codes stay on screen meanwhile.
    func enterMemberCode(_ code: String) async {
        await ask { sheet, pairing in
            sheet.codes = pairing.phase
            try await self.join.enterCode(code)
            try await self.confirm(sheet)
        }
    }

    /// **Confirm**, after an authentication that was cancelled or failed.
    func confirmJoin() async {
        await ask { sheet, _ in try await self.confirm(sheet) }
    }

    private func confirm(_ sheet: JoinSheet) async throws {
        sheet.feedback = .authenticating
        // Any earlier join is settled, and what the person chose for it is over.
        usesAllowRemote = true
        try await join.confirm()
    }

    private func ask(_ step: (JoinSheet, SyncEnrollmentPairing) async throws -> Void) async {
        guard let sheet = joinSheet, let pairing = pairing(of: sheet), pairing.isOpen, !sheet.isAsking else { return }
        (sheet.isAsking, sheet.feedback) = (true, nil)
        do {
            try await step(sheet, pairing)
            sheet.feedback = nil
        } catch {
            sheet.feedback = pairing.isOpen ? SyncSheetFeedback(error) : nil
        }
        (sheet.isAsking, sheet.codes) = (false, nil)
    }

    /// **Merge**, with the plan that was `shown`: a scan may have brought another one since that was drawn. It goes on without
    /// the sheet, which the group's **Cancel** then takes the place of.
    func merge(_ shown: SyncMergeDigests?, allowRemote: Bool) async {
        guard let sheet = joinSheet, let shown, shown == currentPlan, hasSession() else { return }
        (sheet.feedback, sheet.merged) = (nil, shown)
        do {
            try await join.merge(allowRemote: allowRemote)
            // Whether this Mac has joined, the state may no longer say.
            window?.reloadCredentials()
        } catch { sheet.feedback = SyncSheetFeedback(error) }
        if joinSheet == nil { join.dismiss() }
    }
}

extension SyncJoinStep {
    /// Nil once this Mac is a member.
    init?(_ state: SyncJoinState) {
        switch state.step {
        case .waiting: self = .waiting(.add)
        case .reading: self = .waiting(.library)
        case .missingChanges(let mac): self = .waiting(.changes(from: mac))
        case .plan: self = .planReady(addedBy: state.memberName)
        case .merging: self = .waiting(.merge)
        case .joined: return nil
        case .cancelled: self = .cancelled
        case .leaving: self = .leaving
        }
    }
}

private extension SyncJoinValues.Stage {
    /// Nil if the sheet has no screen for it.
    init?(_ state: SyncJoinState) {
        switch (state.step, SyncJoinStep(state)) {
        case (.plan(let plan, let isChanged), _): self = .plan(SyncMergePlanValues(plan), isChanged: isChanged)
        case (.joined, _): self = .joined
        case (_, .waiting(let wait)?): self = .waiting(wait)
        default: return nil
        }
    }
}

extension SyncStop {
    /// What a join that has begun waits for, in the words for an Add. Nil if the App has no sentence for it.
    init?(_ obstacle: SyncJoinObstacle) {
        switch obstacle {
        case .unavailable(let state): self.init(SyncEnrollmentMember.Obstacle.unavailable(state))
        case .failed(let error): self.init(SyncEnrollmentMember.Obstacle.failed(error))
        case .needsUpdate: self = .needsNewerVersion
        case .libraryGone: self = .libraryGone
        case .forkOpen: self = .fork
        // The plan says it itself.
        case .mergeFailed: return nil
        }
    }
}
