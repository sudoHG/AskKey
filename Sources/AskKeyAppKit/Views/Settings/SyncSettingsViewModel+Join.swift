import AskKeyDevices
import AskKeyVault
import Foundation

/// **Join a Synced Library** (credential-sync spec → Joining and the merge plan). The sheet shows its own pairing until this Mac
/// has confirmed, then where `SyncEnrollmentJoin` stands, and closes when that is nothing the sheet has a screen for.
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
        }

        fileprivate var step = Step.link(nil)
        fileprivate var feedback: SyncSheetFeedback?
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
    }

    // MARK: Values

    /// Nil when there is no sheet, or nothing for it to show.
    var joinValues: SyncJoinValues? {
        guard let joinSheet, let stage = stage(of: joinSheet) else { return nil }
        var values = SyncJoinValues(stage: stage, feedback: joinSheet.feedback)
        if case .waiting = stage { values.stop = join.state?.obstacle.flatMap(SyncStop.init) }
        return values
    }

    private func pairing(of sheet: JoinSheet) -> SyncEnrollmentPairing? {
        join.pairing === sheet.earlier ? nil : join.pairing
    }

    private func stage(of sheet: JoinSheet) -> SyncJoinValues.Stage? {
        switch sheet.step {
        case .link(let problem): return .link(problem)
        case .refused(let refusal): return .refused(refusal)
        case .joining: break
        }
        guard let phase = pairing(of: sheet)?.phase else { return .connecting }
        switch phase {
        case .confirmed: break
        case .memberCodeAccepted: return .pairing(sheet.codes ?? phase)
        default: return .pairing(phase)
        }
        if let state = join.state {
            guard case .waiting(let wait)? = SyncJoinStep(state) else { return nil }
            return .waiting(wait)
        }
        // It has not begun yet, or how it ended is still being read.
        guard sheet.hasBegun, let members, !members.isJoining else { return .waiting(.add) }
        return members.declinedBy.map(SyncJoinValues.Stage.declined(by:))
    }

    var joinActions: SyncJoinActions {
        SyncJoinActions(
            open: { self.open($0) },
            enter: { code in Task { await self.enterMemberCode(code) } },
            confirm: { Task { await self.confirmJoin() } },
            // The plan and the merge come with the next part of T15.
            setAllowRemote: { _ in },
            merge: {},
            cancel: { self.leaveJoinSheet() },
            close: { Task { await self.closeJoinSheet() } })
    }

    // MARK: Opening and closing

    func joinLibrary() {
        guard sheet == nil, joinSheet == nil else { return }
        joinSheet = JoinSheet(after: join.pairing)
    }

    /// **Close** ends nothing. What the sheet has said is not said again in the group.
    func closeJoinSheet() async {
        let stage = joinValues?.stage
        joinSheet = nil
        if case .declined? = stage { await dismiss(.declined) }
    }

    /// **Cancel**, or the end of the page or of the management session. Only a pairing ends with it, so once this Mac has
    /// confirmed this cancels nothing, whichever came first.
    func leaveJoinSheet() {
        guard let sheet = joinSheet else { return }
        let pairing = pairing(of: sheet)
        sheet.call?.cancel()
        joinSheet = nil
        Task { await pairing?.cancel() }
    }

    /// After every change: the sheet closes if it has nothing to show. What is set here is followed, so it is set once.
    func settleJoinSheet(at stage: SyncJoinValues.Stage?, _ state: SyncJoinState?) {
        guard let sheet = joinSheet else { return }
        switch stage {
        case nil: joinSheet = nil
        case .waiting? where state != nil && !sheet.hasBegun: sheet.hasBegun = true
        default: break
        }
    }

    // MARK: Steps

    /// **Continue**.
    func open(_ link: String) {
        guard let sheet = joinSheet, case .link = sheet.step else { return }
        (sheet.earlier, sheet.step) = (join.pairing, .joining)
        sheet.call = Task {
            do { try await join.join(linkText: link) } catch {
                switch error {
                case PairingQRPayloadError.expired: sheet.step = .link(.expired)
                case is PairingQRPayloadError: sheet.step = .link(.notALink)
                default:
                    // What ended the session has a screen of its own.
                    if case .ended? = pairing(of: sheet)?.phase { return }
                    sheet.step = .refused(SyncStartRefusal(joining: error))
                }
            }
        }
    }

    /// The code that the other Mac shows. Once it is accepted the person confirms, and the codes stay on screen meanwhile.
    func enterMemberCode(_ code: String) async {
        await ask { sheet, pairing in
            sheet.codes = pairing.phase
            try await self.join.enterCode(code)
            sheet.feedback = .authenticating
            try await self.join.confirm()
        }
    }

    /// **Confirm**, after an authentication that was cancelled or failed.
    func confirmJoin() async {
        await ask { sheet, _ in
            sheet.feedback = .authenticating
            try await self.join.confirm()
        }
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

extension SyncStartRefusal {
    /// Why no join began.
    init(joining error: any Error) {
        self = switch error {
        case DeviceTransportError.networkUnavailable, DeviceTransportError.connectionLost, DeviceTransportError.rateLimited,
             DeviceTransportError.serviceUnavailable:
            .device(.iCloudUnavailable)
        default: SyncStartRefusal(SyncEnrollmentMember.Obstacle(error))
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
        // The words for a fork come with T16a, and a plan says itself that its merge failed.
        case .forkOpen, .mergeFailed: return nil
        }
    }
}
