import AskKeyDevices
import AskKeyVault
import Foundation

/// What **Add a Mac to Sync…** is drawn from: the pairing, and what no `SyncEnrollmentPhase` says.
struct SyncAddValues: Equatable {
    enum Stage: Equatable {
        case preparing
        case refused(SyncStartRefusal)
        /// The member's phases. `confirmed` stands for an Add of which nothing else is known yet.
        case pairing(SyncEnrollmentPhase)
        /// The link expired before a request was frozen, and its session with it.
        case linkExpired
        /// From the joining Mac's confirmation (kind 3) on.
        case adding(mac: String, upload: SyncUpload?)
        /// The Add is confirmed, also if a Cancel came too late.
        case added(mac: String)
    }

    var stage: Stage
    /// The consent founds a library, so it also asks for Use Allow from other Macs.
    var founds = false
    /// How many undecided changes the founding ends.
    var undecidedCount = 0
    /// **Copy Link** has copied the link that is shown.
    var hasCopied = false
    var feedback: SyncSheetFeedback?
    var stop: SyncStop?
}

/// What **Join a Synced Library…** is drawn from.
struct SyncJoinValues: Equatable {
    enum Stage: Equatable {
        case link(SyncLinkProblem?)
        /// From **Continue** until the pairing has a phase.
        case connecting
        case refused(SyncStartRefusal)
        /// The joining Mac's phases. `confirmed` stands for `waiting(.add)`.
        case pairing(SyncEnrollmentPhase)
        /// After this Mac's confirmation (kind 3).
        case waiting(SyncJoinWait)
        /// `isChanged`: the plan is another one than the person confirmed.
        case plan(SyncMergePlanValues, isChanged: Bool)
        case joined
        /// The deadline passed and no Add came.
        case declined(by: String)
    }

    var stage: Stage
    /// What the person chose for Use Allow from other Macs, on at first. It outlives the sheet: whoever has turned it off
    /// finds it off when the plan is there again.
    var usesAllowRemote = true
    var feedback: SyncSheetFeedback?
    var stop: SyncStop?
}

/// Why an Add or a join can't start.
enum SyncStartRefusal: Equatable {
    case needsNewerVersion
    case full
    /// This Mac's keys, its account or iCloud, as for a phone.
    case device(PairingStartFailure)
    /// What is stored about the library or an enrollment does not open.
    case unreadable
    /// The other Mac ended sync on its own side only, so the library still lists it.
    case stillListed
    case other
}

enum SyncLinkProblem: Equatable {
    case notALink
    case expired
}

/// A founder's first upload.
struct SyncUpload: Equatable {
    let confirmed: Int
    let total: Int
}

/// What the person's last action came to.
enum SyncSheetFeedback: Equatable {
    case authenticating
    case pairing(PairingFeedback)
    case failed
}

/// A button may be pressed twice before the next values are drawn. The model answers only the first press, as
/// `DevicesSettingsModel` does for an iPhone.
struct SyncAddActions {
    let copy: (SyncEnrollmentLink) -> Void
    /// **New Link**: another link, in the same sheet.
    let renew: () -> Void
    let enter: (String) -> Void
    /// **Add**, with what the person chose for Use Allow from other Macs; nil for a member.
    let add: (Bool?) -> Void
    /// Ends the pairing.
    let cancel: () -> Void
    /// Ends nothing.
    let close: () -> Void
}

/// A button may be pressed twice before the next values are drawn. The model answers only the first press, as
/// `DevicesSettingsModel` does for an iPhone.
struct SyncJoinActions {
    let open: (String) -> Void
    let enter: (String) -> Void
    /// **Confirm** once more, after a cancelled or failed authentication.
    let confirm: () -> Void
    let setAllowRemote: (Bool) -> Void
    /// **Merge**, with the plan that is drawn and `usesAllowRemote` as it stands.
    let merge: () -> Void
    /// Ends the pairing.
    let cancel: () -> Void
    /// Ends nothing.
    let close: () -> Void
}
