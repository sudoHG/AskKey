import AskKeyDevices
import AskKeyVault
import Foundation

/// Everything Settings → Devices → Sync is drawn from (credential-sync spec → Mac App and copy). The members, their names
/// and the Mac that removed this one are read from the list of members, and the rest of what a status names from its own fields,
/// so nothing has to be said twice.
struct SyncSettingsValues: Equatable {
    var state: SyncServicesState
    /// As the paired devices above have them: they say why nothing can begin, and whether a wait lasts.
    var availability: DeviceServicesAvailability
    var account: DeviceAccountStatus
    /// A phone is being paired, or a founding, an Add or a join is starting.
    var isPairing = false
    /// All Macs that the library's chain admitted, also those that left.
    var admissions: [SyncMemberList.Entry] = []
    /// This Mac's own admission, once it has one.
    var ownAdmission: SyncDigest?
    /// The other members whose last head does not say that they follow the chain to its end.
    var behind: Set<SyncDigest> = []
    /// Nil until it is read.
    var allowRemote: SyncAllowRemoteValue?
    /// The person is asked, or the answer is being stored.
    var isSettingAllowRemote = false
    /// What the credentials are called that the status knows by their ID.
    var credentials: [String: SyncCredentialLabel] = [:]
    /// What this Mac has begun and not ended.
    var begun: SyncBegun?
    /// The person dismissed that this Mac was removed, or that its identity was reset.
    var isEndDismissed = false
    /// The Mac whose Add never came for the last join, until the person dismisses it.
    var declinedBy: String?
    /// The oldest first, without those the person dismissed.
    var notices: [SyncMemberNotice] = []
    /// What `SyncConflictViewModel` has read.
    var decisions = SyncDecisions()
    /// The last **Mark as Revoked** still counts, and no other one does.
    var isMarkingRevoked = false
    /// The recovery key and the ways out of a library. Nil until they are connected: then nothing of them is drawn.
    var library: SyncLibraryValues?

    func name(_ admission: SyncDigest) -> String? {
        admissions.first { $0.admission == admission }?.name
    }
}

/// A credential's name and, if agents can't have one of its mappings, that mapping.
struct SyncCredentialLabel: Equatable {
    let name: String
    var deniedMapping: String?
}

/// A founding, an Add or a join that has begun and not ended.
struct SyncBegun: Equatable {
    enum Step: Equatable {
        /// A founder's Add or a member's.
        case adding(mac: String)
        /// The same, taken back. Nobody knows yet whether that came in time, and before this Mac is a member only another
        /// **Cancel** asks again.
        case cancellingAdd
        /// A founding without an Add, after a Start Over or a restore.
        case founding(isRunning: Bool)
        case joining(SyncJoinStep)
    }

    var step: Step
    /// Why nothing carries it on now. The line above a member's Macs may have said it already.
    var stop: SyncStop?
    /// The last **Cancel** still runs.
    var isCancelling = false
}

/// Where a join stands once this Mac has confirmed it (kind 3).
enum SyncJoinStep: Equatable {
    case waiting(SyncJoinWait)
    /// With the Mac that added this one.
    case planReady(addedBy: String)
    /// Taken back before its Add was there: as if it had never begun.
    case cancelled
    /// Taken back once its Add was there, so this Mac has to leave.
    case leaving
}

/// What a join waits for, which the group and the sheet say in the same words.
enum SyncJoinWait: Equatable {
    /// Its Add.
    case add
    case library
    /// The same, after ten minutes.
    case changes(from: String)
    /// The merge that the person has confirmed.
    case merge
}

/// What stops a founding, an Add or a join.
enum SyncStop: Equatable {
    case otherAccount
    case iCloud
    case needsNewerVersion
    case notResponding
    case identityUnusable
    case storageFull
    case libraryGone
    case full
    /// Until the person has chosen a list.
    case fork
}

/// What the views of the group call. What is nil has no flow yet, and its button is not drawn.
struct SyncSettingsActions {
    enum Dismissal: Hashable {
        /// That this Mac was removed, or that its identity was reset.
        case end
        /// That the other Mac didn't add this one.
        case declined
        case notice(SyncMemberNotice)
    }

    let addMac: () -> Void
    let joinLibrary: (() -> Void)?
    let continueAdd: () -> Void
    let reviewMerge: () -> Void
    let cancelBegun: () -> Void
    let dismiss: (Dismissal) -> Void
    let ignoreSetAside: () -> Void
    let setAllowRemote: (Bool) -> Void
    /// Opens the sheet of `SyncConflictViewModel` for a row.
    var decide: (SyncDecisionRow) -> Void = { _ in }
    /// Opens the sheet of `SyncChooserModel`.
    var chooseList: () -> Void = {}
    /// Of the Mac that is gone.
    var markRevoked: (SyncDigest, [SyncExposureEntry]) -> Void = { _, _ in }
    /// What `SyncSettingsValues.library` adds.
    var perform: (SyncGroupAction) -> Void = { _ in }
}
