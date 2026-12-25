import AskKeyVault
import Foundation

// MARK: The recovery key

/// A key that this Mac has made, for as long as its screen is open. It prints redacted.
struct SyncShownRecoveryKey: Equatable {
    let key: BackupRecoveryKey
    /// The person has typed its last group, as the flow reads it.
    var isConfirmed = false
    /// Why **Done** did not get through.
    var failure: SyncFailure?

    static func == (left: Self, right: Self) -> Bool {
        left.key.groupedText == right.key.groupedText && left.isConfirmed == right.isConfirmed && left.failure == right.failure
    }
}

/// What **Create…** and **Replace…** are drawn from. A Remove and a restore end with it too.
enum SyncRecoveryKeyStage: Equatable {
    case offer
    /// From the system authentication until the chain names the key.
    case working
    case failed(SyncFailure)
    case key(SyncShownRecoveryKey)
    /// Another Mac has changed the key while this one was shown.
    case overtaken
}

/// A button may be pressed twice before the next values are drawn. The model answers only the first press, as with the other
/// sync sheets.
struct SyncRecoveryKeyActions {
    let create: () -> Void
    /// Ends the offer.
    let later: () -> Void
    let tryAgain: () -> Void
    let copy: () -> Void
    /// What is typed of the last group, which no value holds.
    let type: (String) -> Void
    let done: () -> Void
    let close: () -> Void
}

// MARK: Remove a Mac

struct SyncRemoveValues: Equatable {
    enum Stage: Equatable {
        /// Whether the Mac is lost.
        case asking
        case confirming
        case removing
        case recoveryKey(SyncRecoveryKeyStage)
    }

    enum RecoveryKey: Equatable {
        case none, setByThatMac, setByAnother
    }

    let mac: String
    var stage = Stage.asking
    /// What the Remove would do is known. Until then nobody can answer.
    var isReviewed = true
    /// The Macs that it added and that are still members, without this one.
    var added: [String] = []
    var recoveryKey = RecoveryKey.none
    /// What becomes of a key that another Mac has set.
    var choice = SyncRecoveryKeyChoice.keep
    /// **Replace…** has a flow. Otherwise it is not drawn.
    var canReplaceKey = false
    /// This Mac will be the only one.
    var leavesOneMember = false
    var isAuthenticating = false
    /// It would do something else than the person has confirmed.
    var isChanged = false
    var failure: SyncFailure?

    var canBeAnswered: Bool { isReviewed && failure == nil }

    /// The new key ends with the sheet, and so does the Remove.
    var replacesKey: Bool { recoveryKey == .setByAnother && choice == .replace }

    var leavesOneWithoutKey: Bool {
        leavesOneMember && (recoveryKey != .setByAnother || choice == .clear)
    }
}

enum SyncRecoveryKeyChoice: Hashable {
    case keep, clear, replace
}

struct SyncRemoveActions {
    /// Whether the Mac is lost or out of the person's control.
    let answer: (Bool) -> Void
    let back: () -> Void
    let choose: (SyncRecoveryKeyChoice) -> Void
    let remove: () -> Void
    /// Ends the Remove, unless it has got through.
    let cancel: () -> Void
    /// Ends nothing.
    let close: () -> Void
    let recoveryKey: SyncRecoveryKeyActions
}

// MARK: Restore from iCloud

struct SyncRestoreValues: Equatable {
    enum Stage: Equatable {
        case key(SyncRestoreKeyProblem?)
        /// Until the replacing begins, also when it is read once more after **Restore**.
        case reading
        case library(SyncRestoreLibrary)
        /// Only a changed preview shows the library again.
        case preview(SyncRestoreCounts, changedLibrary: SyncRestoreLibrary? = nil)
        case replacing
        /// The credentials are here, and the founding of their new library has stopped. The group carries it on.
        case foundingStopped
        case recoveryKey(SyncRecoveryKeyStage)
    }

    var stage: Stage
    var isAuthenticating = false
    var failure: SyncFailure?
}

enum SyncRestoreKeyProblem: Equatable {
    case typo
    case opensNothing
    /// Replaced or removed on that day.
    case replaced(Date)
}

/// The library that the key opens.
struct SyncRestoreLibrary: Equatable {
    /// Its members. Empty once every Mac has left it.
    let macs: [String]
    let lastActive: Date
}

/// What a restore would do, in numbers.
struct SyncRestoreCounts: Equatable {
    /// The credentials on this Mac, those in the Recycle Bin included.
    var replaced = 0
    var added = 0
    var missing = 0
    var conflicts = 0
    var needingUpdate = 0
    /// This Mac's own changes that nobody has decided.
    var undecided = 0
}

struct SyncRestoreActions {
    /// The key as far as it is typed, which no value holds.
    let type: (String) -> Void
    let open: (String) -> Void
    /// **Continue** with the library that the key opens.
    let review: () -> Void
    let exportBackup: () -> Void
    let restore: () -> Void
    /// Ends the restore. Nothing is replaced.
    let cancel: () -> Void
    /// Ends nothing.
    let close: () -> Void
    let recoveryKey: SyncRecoveryKeyActions
}
