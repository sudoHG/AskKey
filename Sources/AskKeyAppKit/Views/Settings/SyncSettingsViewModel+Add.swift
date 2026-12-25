import AskKeyDevices
import AskKeyVault
import Foundation

/// **Add a Mac to Sync** (credential-sync spec → Founding and adding a Mac). The sheet shows where `SyncEnrollmentMember`
/// stands, and closes when that is nothing the sheet has a screen for.
extension SyncSettingsViewModel {
    /// One sheet, from its button until it closes. What a call brings late reaches its own sheet and never the next one.
    @Observable
    @MainActor
    final class AddSheet {
        /// This Mac was in no library when the sheet opened.
        let founds: Bool
        /// How many undecided changes end when this Mac founds a library.
        fileprivate(set) var undecidedCount = 0
        fileprivate(set) var feedback: SyncSheetFeedback?
        /// What the library said when the person had consented.
        fileprivate(set) var refusal: SyncStartRefusal?
        /// From the button until the enrollment has a link or a refusal.
        fileprivate(set) var isStarting = false
        /// It has said that the Mac is added. What this Mac changes later is no part of the upload, and sync that goes on
        /// after a stop takes nothing back.
        fileprivate(set) var hasSaidAdded = false
        /// A code is being checked, or the consent asked for.
        fileprivate var isAsking = false
        /// The session showed its link last. No phase of one that has ended says it, and a phase may hold a code.
        private var showedLink = false

        fileprivate init(founds: Bool) { self.founds = founds }

        func follow(_ phase: SyncEnrollmentPhase?) {
            guard let phase else { return }
            showedLink = if case .showingLink = phase { true } else { false }
        }

        fileprivate func stage(after reason: PairingEndReason) -> SyncAddValues.Stage {
            reason == .expired && showedLink ? .linkExpired : .pairing(.ended(reason))
        }
    }

    struct CopiedLink {
        let link: SyncEnrollmentLink
        let copy: ClipboardController.Copy
    }

    // MARK: Values

    /// Nil when there is no sheet, or nothing for it to show.
    var addValues: SyncAddValues? {
        guard let sheet, let stage = stage(of: sheet) else { return nil }
        var values = SyncAddValues(stage: stage, founds: sheet.founds, undecidedCount: sheet.undecidedCount, feedback: sheet.feedback)
        if case .pairing(.showingLink(let link)) = stage { values.hasCopied = copied?.link == link }
        if case .adding(_, let obstacle?) = enrollment.state { values.stop = SyncStop(obstacle) }
        return values
    }

    private func stage(of sheet: AddSheet) -> SyncAddValues.Stage? {
        if let refusal = sheet.refusal { return .refused(refusal) }
        if sheet.isStarting { return .preparing }
        switch enrollment.state {
        case .preparing: return .preparing
        case .pairing: return enrollment.pairing?.phase.map(SyncAddValues.Stage.pairing) ?? .preparing
        case .sessionEnded(let reason): return sheet.stage(after: reason)
        case .refused(let obstacle): return .refused(SyncStartRefusal(obstacle))
        // The group has **Continue**.
        case .adding(_, waitingFor: let obstacle?) where !isResuming && obstacle.isLeftToTheGroup: return nil
        case .adding(let mac, _): return .adding(mac: mac, upload: nil)
        case .added(let mac):
            // The other Mac can merge only once it can read the whole library.
            if !sheet.hasSaidAdded, case .running(let upload) = upload { return .adding(mac: mac.name, upload: upload) }
            return .added(mac: mac.name)
        case .idle, .ending, .notAdded, .unreadable: return nil
        }
    }

    private enum Upload {
        /// Nil until it is known how far it is.
        case running(SyncUpload?)
        /// Everything is in CloudKit, or sync has stopped for a reason that the group shows.
        case ended
    }

    private var upload: Upload {
        if SyncSettingsPresentation.isStopped(sync.state, availability: devices.availability) { return .ended }
        guard case .running(let status?) = sync.state else { return .running(nil) }
        let total = status.itemCount - status.notSynced.values.count(where: \.isLasting)
        return status.confirmedCount >= total ? .ended : .running(SyncUpload(confirmed: status.confirmedCount, total: total))
    }

    var addActions: SyncAddActions {
        SyncAddActions(
            copy: { self.copy($0) },
            renew: { Task { await self.renewLink() } },
            enter: { code in Task { await self.enter(code) } },
            add: { allowRemote in Task { await self.consent(allowRemote: allowRemote) } },
            cancel: { Task { await self.cancelAdd() } },
            close: { self.finishAdd() })
    }

    // MARK: Opening and closing

    func addMac() async {
        guard mayOpen() else { return }
        let founds = switch state {
        case .running, .waiting: false
        case .undetermined, .storageUnavailable, .noLibrary, .unfinished, .ended, .unreadable: true
        }
        let sheet = AddSheet(founds: founds)
        self.sheet = sheet
        await start(sheet)
    }

    /// **New Link**: another session, in the same sheet.
    func renewLink() async {
        guard let sheet, !sheet.isStarting else { return }
        (sheet.isStarting, sheet.feedback) = (true, nil)
        await enrollment.pairing?.cancel()
        await start(sheet)
    }

    private func start(_ sheet: AddSheet) async {
        sheet.isStarting = true
        if sheet.founds {
            let vault = sync.vault
            // The consent has to name them, so without the number there is none.
            switch await SyncServices.stored({ try vault.syncDecisionsEnding() }) {
            case .success(let count): sheet.undecidedCount = count
            case .failure: sheet.refusal = .other
            }
        }
        if self.sheet === sheet, sheet.refusal == nil { await enrollment.start() }
        sheet.isStarting = false
        settleSheet()
    }

    /// **Continue**, with a consent that has ended or an Add that waits. While an earlier one goes on, it shows that.
    func continueAdd() async {
        guard mayOpen(), hasSession() else { return }
        sheet = AddSheet(founds: false)
        guard !isResuming else { return }
        isResuming = true
        await enrollment.resume()
        isResuming = false
        settleSheet()
    }

    /// **Cancel**, which is there until the other Mac has confirmed. If that has just come in, this still takes it back.
    func cancelAdd() async {
        guard sheet != nil else { return }
        closeSheet()
        await enrollment.cancel()
    }

    /// **Close** and **Done** end nothing.
    func closeSheet() {
        sheet = nil
        settleSheet()
    }

    /// The page or the management session has ended.
    func leaveSheet() {
        let pairing = enrollment.pairing
        closeSheet()
        Task { await pairing?.cancel() }
    }

    /// After every change: the sheet closes if it has nothing to show, and what has ended without one is done with. The list
    /// shows a new Mac anyway.
    func settleSheet() {
        if let copied, enrollment.pairing?.phase != .showingLink(copied.link) || sheet == nil {
            copied.copy.clear()
            self.copied = nil
        }
        if let sheet {
            guard let stage = stage(of: sheet) else { return closeSheet() }
            if case .added = stage { sheet.hasSaidAdded = true }
        } else {
            switch enrollment.state {
            case .sessionEnded, .refused, .added, .notAdded: enrollment.dismiss()
            case .idle, .preparing, .pairing, .adding, .ending, .unreadable: break
            }
        }
    }

    // MARK: Steps

    func copy(_ link: SyncEnrollmentLink) {
        // A click may still arrive when the link has expired, or while the sheet goes to another step or closes.
        let remaining = link.qrExpiry.timeIntervalSince(devices.coordinator.now)
        guard sheet != nil, enrollment.pairing?.phase == .showingLink(link), remaining > 0 else { return }
        copied = CopiedLink(link: link, copy: clipboard.copy(link.text, clearAfter: remaining))
    }

    func enter(_ code: String) async {
        await ask { try await $1.enterCode(code) }
    }

    /// **Add**. `allowRemote` is nil on a member, which is not asked.
    func consent(allowRemote: Bool?) async {
        await ask { sheet, pairing in
            sheet.feedback = .authenticating
            do { try await self.enrollment.consent(allowRemote: allowRemote ?? false) } catch let refusal as SyncAddRefusal {
                sheet.refusal = SyncStartRefusal(.library(refusal))
                await pairing.cancel()
            }
        }
    }

    private func ask(_ step: (AddSheet, SyncEnrollmentPairing) async throws -> Void) async {
        guard let sheet, let pairing = enrollment.pairing, !sheet.isAsking else { return }
        (sheet.isAsking, sheet.feedback) = (true, nil)
        do {
            try await step(sheet, pairing)
            sheet.feedback = nil
        } catch {
            // What ended the session has a screen of its own.
            sheet.feedback = pairing.isOpen ? SyncSheetFeedback(error) : nil
        }
        sheet.isAsking = false
    }
}

extension SyncSheetFeedback {
    /// As for a phone (`DeviceCoordinator+Pairing.swift`).
    init(_ error: any Error) {
        self = switch error {
        case DeviceMessengerError.invalidCodeFormat: .pairing(.invalidCodeFormat)
        case DeviceMessengerError.wrongCode(let remaining): .pairing(.wrongCode(attemptsRemaining: remaining))
        case DeviceIdentityError.authenticationCancelled: .pairing(.authenticationCancelled)
        case DeviceIdentityError.authenticationFailed, DeviceIdentityError.authenticationUnavailable: .pairing(.authenticationFailed)
        default: .failed
        }
    }
}

private extension SyncNotSyncedReason {
    /// Nothing that this Mac does sends it. One that has timed out is sent again.
    var isLasting: Bool {
        switch self {
        case .tooLarge, .invalid, .refused: true
        case .awaitsDecision, .timedOut: false
        }
    }
}

private extension SyncEnrollmentMember.Obstacle {
    /// Nothing that the sheet could say, and nothing that passes while it waits.
    var isLeftToTheGroup: Bool {
        switch self {
        case .needsConsent: true
        case .library: SyncStop(self) == nil
        case .enrollment, .unavailable, .failed, .identity: false
        }
    }
}

extension SyncStartRefusal {
    /// Why nothing began.
    init(_ obstacle: SyncEnrollmentMember.Obstacle) {
        self = switch obstacle {
        case .library(.needsNewerVersion): .needsNewerVersion
        case .library(.full): .full
        case .library(.alreadyMember): .stillListed
        case .enrollment(.devices(let failure)): .device(failure)
        case .enrollment(.unreadable): .unreadable
        case .identity(.secureEnclaveUnavailable): .device(.secureEnclaveUnavailable)
        case .identity(.unusable): .device(.identityUnusable)
        case .identity(.keyCreationFailed): .device(.keyCreationFailed)
        case .identity(.authenticationCancelled), .identity(.authenticationFailed), .identity(.authenticationUnavailable):
            .device(.storageUnavailable)
        case .unavailable(.waiting(let account)): .device(.accountUnavailable(account))
        case .failed(.networkUnavailable), .failed(.timedOut), .failed(.rateLimited): .device(.iCloudUnavailable)
        case .library, .enrollment, .unavailable, .failed, .needsConsent: .other
        }
    }
}

extension SyncStop {
    /// What an Add that has begun waits for. Nil if the App has no sentence for it.
    init?(_ obstacle: SyncEnrollmentMember.Obstacle) {
        switch obstacle {
        case .unavailable(.waiting(.accountChanged)): self = .otherAccount
        case .library(.needsNewerVersion): self = .needsNewerVersion
        case .library(.full): self = .full
        case .failed(.notResponding): self = .notResponding
        case .failed(.quotaExceeded): self = .storageFull
        case .failed(.zoneMissing): self = .libraryGone
        case .identity(.unusable): self = .identityUnusable
        case .unavailable, .failed: self = .iCloud
        case .enrollment, .library, .identity, .needsConsent: return nil
        }
    }
}
