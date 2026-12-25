import AskKeyDevices
import AskKeyVault
import Foundation

/// Everything Settings → Devices → Sync is drawn from (credential-sync spec → Mac App and copy). The members, their names
/// and the Mac that removed this one are read from the admissions, and the rest of what a status names from its own fields,
/// so nothing has to be said twice.
struct SyncSettingsValues: Equatable {
    var state: SyncServicesState
    /// As the paired devices above have them: they say why nothing can begin, and whether a wait lasts.
    var availability: DeviceServicesAvailability
    var account: DeviceAccountStatus
    /// A phone is being paired, or a founding, an Add or a join is starting.
    var isPairing = false
    /// All admissions of the library's chain, also those of the Macs that left.
    var admissions: [SyncAdmission] = []
    /// This Mac's own admission, once it has one.
    var ownAdmission: SyncDigest?
    /// The other members of which the last head stands at an earlier position than the end of this Mac's chain.
    var behind: Set<SyncDigest> = []
    var allowRemote = SyncAllowRemoteValue.missing
    /// What the credentials are called that the status knows by their ID.
    var credentials: [String: SyncCredentialLabel] = [:]
    /// What this Mac has begun and not ended.
    var begun: SyncBegun?
    /// The person dismissed that this Mac was removed, or that its identity was reset.
    var isEndDismissed = false
    /// The Mac whose Add never came for the last join, until the person dismisses it.
    var declinedBy: String?
    /// The oldest first, without those the person dismissed.
    var notices: [SyncNotice] = []

    func name(_ admission: SyncDigest) -> String? {
        admissions.first { $0.digest == admission }?.member.displayName
    }
}

/// A credential's name and, if agents can't have one of its mappings, that mapping.
struct SyncCredentialLabel: Equatable {
    let name: String
    var deniedMapping: String?
}

/// What a member is told once, until it dismisses it.
enum SyncNotice: Hashable {
    case joined(SyncDigest)
    case recoveryKeyChanged(by: SyncDigest)
    case restoredFromOlderCopy
}

/// A founding, an Add or a join that has begun and not ended.
struct SyncBegun: Equatable {
    enum Step: Equatable {
        /// A founder's Add or a member's.
        case adding(mac: String)
        case joining(SyncJoinStep)
    }

    var step: Step
    /// Why nothing carries it on now. The line above a member's Macs may have said it already.
    var stop: SyncStop?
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
    case leaveFailed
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
}

/// What the views of the group call.
struct SyncSettingsActions {
    enum Dismissal: Hashable {
        /// That this Mac was removed, or that its identity was reset.
        case end
        /// That the other Mac didn't add this one.
        case declined
        case notice(SyncNotice)
    }

    let addMac: () -> Void
    let joinLibrary: () -> Void
    let continueAdd: () -> Void
    let reviewMerge: () -> Void
    let cancelBegun: () -> Void
    let dismiss: (Dismissal) -> Void
    let ignoreSetAside: () -> Void
    let setAllowRemote: (Bool) -> Void
}
