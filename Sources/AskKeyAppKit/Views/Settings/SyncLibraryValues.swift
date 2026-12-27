import AskKeyDevices
import AskKeyVault
import Foundation

/// What the group in Settings is drawn from for the recovery key and for the ways out of a library: removing a Mac, leaving,
/// deleting the library, starting over and restoring (credential-sync spec → Mac App and copy).
struct SyncLibraryValues: Equatable {
    var recoveryKey = SyncCurrentRecoveryKey.unknown
    /// The founding has left the offer to create one (`offersRecoveryKey`).
    var offersRecoveryKey = false
    /// Where each Remove stands that goes on without its sheet, by the Mac's admission.
    var removals: [SyncDigest: SyncRemovalProgress] = [:]
    /// The Macs that left or were removed.
    var departures: [SyncDeparture] = []
    /// The names of the old library's Macs, while a restore offers to delete it.
    var oldLibrary: [String]?
    /// How many changes that nobody has decided a Start Over ends (`syncDecisionsEnding()`).
    var undecidedCount = 0
    var question: SyncQuestion?
}

enum SyncCurrentRecoveryKey: Equatable {
    /// Nothing has been read yet, which says nothing about a key.
    case unknown
    case notSet
    case set(SyncSetRecoveryKey)
}

struct SyncSetRecoveryKey: Equatable {
    /// The admission that set it.
    let setter: SyncDigest
    var isInICloud = true
    /// Whether the person has confirmed it, if this Mac made it.
    var isSaved = true
}

enum SyncRemovalProgress: Equatable {
    case running
    case failed(SyncFailure)
}

struct SyncDeparture: Equatable {
    let admission: SyncDigest
    /// Nil if it is not known.
    let mac: String?
    /// Whether it was lost is still to be answered: it left without saying so, and it could read something that nobody has
    /// changed since.
    let asks: Bool
}

/// What the person has asked for in the group. One question is open at a time.
struct SyncQuestion: Equatable {
    enum Subject: Equatable {
        case startOver, removeRecoveryKey, deleteLibrary
        case leave(SyncLeaveStep)
        /// These two stand there by themselves, and are the open one from their answer on.
        case departure(SyncDigest, SyncStatement.Exposure)
        case oldLibrary
    }

    var subject: Subject
    /// From the answer, with its system authentication, until the action has ended.
    var isRunning = false
    /// What the last answer came to.
    var failure: SyncFailure?
    /// Nothing has begun yet, so **Cancel** still calls it off.
    var isAuthenticating = false

    /// What the person has answered has not ended. Nor has a Leave that still sends or did not get through: it goes out before
    /// whatever this Mac says next.
    var isActing: Bool {
        switch subject {
        case .leave(.unsent), .leave(.failed): true
        default: isRunning
        }
    }
}

enum SyncLeaveStep: Equatable {
    /// Also while it runs, after **Try Again** too, but for the time in which this Mac still sends.
    case asked
    /// With the credentials that CloudKit has not confirmed, as far as their names are known, and how many changes wait.
    case unsent([String], count: Int)
    /// It did not get through, and runs only once it ends sync on this Mac alone. A cancelled authentication is none of this: it
    /// asks again.
    case failed
}

/// Why something did not get through, in the words of the other sync screens.
enum SyncFailure: Equatable {
    case refused(SyncStartRefusal)
    case stopped(SyncStop)
    case authenticationCancelled, authenticationFailed
    case other
}

/// What the buttons of these parts of the group do. The model answers only the first press.
enum SyncGroupAction: Equatable {
    case restore, eraseLocalData
    case remove(SyncDigest)
    case createRecoveryKey, replaceRecoveryKey, declineRecoveryKey
    /// These open their question.
    case removeRecoveryKey, startOver, deleteLibrary, leave
    /// **Cancel** and the answer of the open question. After a Leave that did not get through, `confirm` tries it again.
    case cancel, confirm
    /// Without the credentials that CloudKit has not confirmed.
    case leaveAnyway
    /// Without a word to the other Macs.
    case leaveHereOnly
    case answerDeparture(SyncDigest, SyncStatement.Exposure)
    case keepOldLibrary, deleteOldLibrary
}

extension SyncSettingsValues {
    var isActing: Bool { library?.question?.isActing == true }

    /// A Mac's name, or what stands for it.
    func macName(_ admission: SyncDigest) -> String { name(admission) ?? "Mac" }
}

extension SyncFailure {
    var notice: DevicesPresentation.Notice {
        switch self {
        case .stopped(let stop): SyncSettingsPresentation.line(of: stop)
        case .refused(let refusal): warning(SyncSheetPresentation(SyncJoinValues(stage: .refused(refusal))).message)
        case .authenticationCancelled: warning(PairingSheetPresentation.authenticationFeedback(.authenticationCancelled))
        case .authenticationFailed: warning(PairingSheetPresentation.authenticationFeedback(.authenticationFailed))
        case .other: warning(nil)
        }
    }

    /// A flow keeps why it did not get through. That a call did not respond is over once the status no longer says so, and then
    /// the flow only has to be tried again.
    func asOf(_ status: SyncStatus?) -> SyncFailure {
        self == .stopped(.notResponding) && status?.fetchFailure != .notResponding ? .other : self
    }

    /// Whether **Try Again** may come to anything else. Not where it takes an update, another library or another Apple Account.
    var canTryAgain: Bool {
        switch self {
        case .stopped(.needsNewerVersion), .stopped(.libraryGone), .stopped(.otherAccount): false
        case .refused, .stopped, .authenticationCancelled, .authenticationFailed, .other: true
        }
    }

    private func warning(_ text: String?) -> DevicesPresentation.Notice {
        .init(text: text ?? appLocalized("That didn't work. Try again."), isWarning: true)
    }
}
