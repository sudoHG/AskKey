import AskKeyDevices
import Foundation

/// What one screen of **Add a Mac to Sync** or **Join a Synced Library** shows (credential-sync spec → Mac App and copy):
/// one sentence, what belongs to it, and the buttons in their order. It holds a code as the `PairingCode` itself, which
/// prints redacted, and never its digits.
struct SyncSheetPresentation: Equatable {
    enum Content: Equatable {
        /// The sentence says it all.
        case none
        /// To copy, for as long as it is valid.
        case link(SyncEnrollmentLink)
        case linkExpired
        case linkEntry
        /// With the other Mac's name once it is known.
        case waiting(mac: String?)
        case progress(SyncUpload)
        /// The field for the code that `mac` shows.
        case codeEntry(mac: String)
        /// A code to read out, for the field on the other Mac.
        case code(PairingCode)
        /// Both, on the joining Mac.
        case codeThenEntry(PairingCode, mac: String)
        /// The codes matched, and system authentication is to follow.
        case confirmation
        case consent(asksAllowRemote: Bool)
        case plan(SyncMergePlanValues, isChanged: Bool)
    }

    enum Button: Equatable {
        case cancel, close, done
        case copyLink(SyncEnrollmentLink)
        case renewLink
        case open, enter, confirm, add
        /// Off while something stops the join.
        case merge(isEnabled: Bool)
    }

    let title: String
    /// Nil where the title and the content say it.
    let message: String?
    let content: Content
    var feedback: DevicesPresentation.Notice?
    /// The primary one last. **Cancel** ends the pairing and is there until the confirmation (kind 3), and **Close** only from
    /// then on, because the work goes on.
    let buttons: [Button]
    /// The person has been asked, or the last answer is being checked.
    let isBusy: Bool

    private init(title: String, _ message: String?, _ content: Content, _ buttons: [Button],
                 feedback: SyncSheetFeedback? = nil, stop: SyncStop? = nil) {
        (self.title, self.message, self.content, self.buttons) = (title, message, content, buttons)
        self.feedback = stop.map(SyncSettingsPresentation.line(of:)) ?? feedback.map(Self.notice)
        isBusy = feedback == .authenticating
    }

    // MARK: Add a Mac to Sync

    init(_ values: SyncAddValues, now: Date) {
        func screen(_ message: String, _ content: Content, _ buttons: [Button]) -> Self {
            Self(title: appLocalized("Add a Mac to Sync"), message, content, buttons, feedback: values.feedback, stop: values.stop)
        }
        let expired = screen(Self.expiredLink, .linkExpired, [.cancel, .renewLink])
        self = switch values.stage {
        case .preparing: screen(appLocalized("Preparing…"), .waiting(mac: nil), [.cancel])
        case .refused(let refusal): screen(Self.text(refusal), .none, [.close])
        case .linkExpired: expired
        case .pairing(.showingLink(let link)):
            link.qrExpiry > now ? screen(appLocalized("On the other Mac, choose Join a Synced Library…, then paste this link."),
                                         .link(link), [.cancel, .copyLink(link)]) : expired
        case .pairing(.waitingForJoiner(let peer)):
            screen(SyncSettingsPresentation.text(of: .add), .waiting(mac: peer.displayName), [.cancel])
        case .pairing(.enteringJoinerCode(let peer, _)):
            screen(Self.entryLabel(peer.displayName), .codeEntry(mac: peer.displayName), [.cancel, .enter])
        case .pairing(.consent(let peer)):
            screen(([appLocalizedFormat("“%@” will be able to read every credential. Removing it later can't take that back.",
                                        peer.displayName)] + Self.undecided(values.undecidedCount)).joined(separator: "\n"),
                   .consent(asksAllowRemote: values.founds), [.cancel, .add])
        case .pairing(.showingMemberCode(let code, let peer)):
            screen(Self.codeLabel(peer.displayName), .code(code), [.cancel])
        case .pairing(.confirmed(let result)): Self.adding(result.joinerDisplayName, nil, screen)
        case .adding(let mac, let upload): Self.adding(mac, upload, screen)
        case .added(let mac): screen(appLocalizedFormat("“%@” was added. Finish on that Mac.", mac), .none, [.done])
        case .pairing(.ended(let reason)): screen(Self.text(reason), .none, [.close])
        // The joining Mac's: no session of a member reaches them, and nothing of them belongs here.
        case .pairing(.waitingForChallenge), .pairing(.showingJoinerCode), .pairing(.memberCodeAccepted):
            screen(Self.failure, .none, [.close])
        }
        if values.hasCopied, case .link = content { feedback = .init(text: appLocalized("Copied"), isWarning: false) }
    }

    private static func undecided(_ count: Int) -> [String] {
        [SyncLibraryPresentation.undecided(count)].compactMap { $0 }
    }

    /// The upload is said only while there is something left to send before the Add.
    private static func adding(_ mac: String, _ upload: SyncUpload?, _ screen: (String, Content, [Button]) -> Self) -> Self {
        guard let upload, upload.confirmed < upload.total else {
            return screen(appLocalizedFormat("Adding “%@”…", mac), .waiting(mac: nil), [.close])
        }
        return screen(appLocalizedFormat("Uploading %1$lld of %2$lld…", upload.confirmed, upload.total), .progress(upload), [.close])
    }

    // MARK: Join a Synced Library

    init(_ values: SyncJoinValues) {
        func screen(_ message: String?, _ content: Content, _ buttons: [Button], title: String? = nil) -> Self {
            Self(title: title ?? appLocalized("Join a Synced Library"), message, content, buttons,
                 feedback: values.feedback, stop: values.stop)
        }
        func wait(_ wait: SyncJoinWait, _ button: Button) -> Self {
            screen(SyncSettingsPresentation.text(of: wait), .waiting(mac: nil), [button])
        }
        self = switch values.stage {
        case .link(let problem):
            Self(title: appLocalized("Join a Synced Library"),
                 appLocalized("Paste the link from the other Mac."), .linkEntry, [.cancel, .open],
                 problem: problem)
        case .refused(let refusal): screen(Self.text(refusal), .none, [.close])
        case .connecting, .pairing(.waitingForChallenge): wait(.add, .cancel)
        case .pairing(.showingJoinerCode(let code, let peer, _)):
            screen(Self.codeLabel(peer.displayName), .codeThenEntry(code, mac: peer.displayName), [.cancel, .enter])
        case .pairing(.memberCodeAccepted):
            screen(appLocalized("Confirm to finish pairing."), .confirmation, [.cancel, .confirm])
        case .pairing(.confirmed): wait(.add, .close)
        case .waiting(let what): wait(what, .close)
        case .plan(let plan, let isChanged):
            screen(nil, .plan(plan, isChanged: isChanged), [.close, .merge(isEnabled: values.stop == nil)],
                   title: appLocalized("Review the Merge"))
        case .joined: screen(appLocalized("This Mac joined sync."), .none, [.done])
        case .declined(let mac): screen(appLocalizedFormat("“%@” didn't add this Mac.", mac), .none, [.close])
        case .pairing(.ended(let reason)): screen(Self.text(reason), .none, [.close])
        // The member's.
        case .pairing(.showingLink), .pairing(.waitingForJoiner), .pairing(.enteringJoinerCode), .pairing(.consent),
             .pairing(.showingMemberCode):
            screen(Self.failure, .none, [.close])
        }
    }

    private init(title: String, _ message: String, _ content: Content, _ buttons: [Button], problem: SyncLinkProblem?) {
        (self.title, self.message, self.content, self.buttons, isBusy) = (title, message, content, buttons, false)
        feedback = problem.map { problem in
            let text = switch problem {
            case .notALink: appLocalized("This isn't a sync link.")
            case .expired: Self.expiredLink
            }
            return .init(text: text, isWarning: true)
        }
    }

    // MARK: Codes

    /// Where the person types the code that this Mac shows.
    static func codeLabel(_ mac: String) -> String {
        appLocalizedFormat("Enter this code on “%@”.", mac)
    }

    /// Which Mac shows the code that the person types here.
    static func entryLabel(_ mac: String) -> String {
        appLocalizedFormat("Enter the code shown on “%@”.", mac)
    }

    /// Six half-width digits once white space is gone, which is what the session takes (ADR 0013).
    static func isCode(_ entry: String) -> Bool {
        let scalars = entry.unicodeScalars.filter { !$0.properties.isWhitespace }
        return scalars.count == 6 && scalars.allSatisfy { ("0"..."9").contains($0) }
    }

    // MARK: Sentences

    private static var failure: String { appLocalized("That didn't work. Try again.") }
    private static var expiredLink: String { appLocalized("This link has expired.") }

    private static func notice(_ feedback: SyncSheetFeedback) -> DevicesPresentation.Notice {
        switch feedback {
        case .authenticating: .init(text: appLocalized("Waiting for system authentication…"), isWarning: false)
        case .failed, .pairing(.invalidCodeFormat): .init(text: failure, isWarning: true)
        case .pairing(let feedback):
            .init(text: PairingSheetPresentation.entryFeedback(feedback)
                ?? PairingSheetPresentation.authenticationFeedback(feedback) ?? failure, isWarning: true)
        }
    }

    private static func text(_ refusal: SyncStartRefusal) -> String {
        switch refusal {
        case .needsNewerVersion: SyncSettingsPresentation.text(of: .needsNewerVersion)
        case .full: appLocalized("Sync already has 8 Macs.")
        case .device(let failure): text(failure)
        case .unreadable: appLocalized("This Mac's sync data couldn't be read.")
        case .stillListed: appLocalized("That Mac is still on the list. Remove its old entry first.")
        case .other: failure
        }
    }

    /// In the phone's words, except where those speak of pairing a device, of the iPhone or of the paired devices.
    private static func text(_ failure: PairingStartFailure) -> String {
        switch failure {
        case .managementRequired: appLocalized("Credential management is locked. Unlock it, then try again.")
        case .accountUnavailable(.accountChanged): SyncSettingsPresentation.text(of: .otherAccount)
        case .accountUnavailable(.noAccount):
            appLocalized("iCloud is signed out. Sign in with the same Apple Account as your other Mac.")
        case .accountUnavailable(.temporarilyUnavailable), .accountUnavailable(.unknown), .accountUnavailable(.available),
             .iCloudUnavailable:
            appLocalized("Ask Key can't reach iCloud right now; check the connection.")
        case .identityUnusable: PairingSheetPresentation.endMessage(.identityUnusable)
        case .accountUnavailable(.restricted), .secureEnclaveUnavailable, .storageUnavailable, .keyCreationFailed:
            PairingSheetPresentation.startFailureMessage(failure)
        }
    }

    private static func text(_ reason: PairingEndReason) -> String {
        switch reason {
        // Whichever Mac cancelled, and when no answer came.
        case .cancelled, .cancelledByPeer, .noChallenge: PairingSheetPresentation.endMessage(.cancelled)
        case .codeMismatch, .expired, .identityUnusable: PairingSheetPresentation.endMessage(reason)
        case .deviceLimitReached: text(.full)
        case .commitmentMismatch, .conflictingChallenge, .undoneByPeer, .secondRequest, .keyConflict, .peerRemoved: failure
        }
    }
}
