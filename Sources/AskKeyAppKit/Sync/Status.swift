import AskKeyDevices
import AskKeyVault
import Foundation

/// What a member can say about its sync, as values (credential-sync spec → Mac App and copy). The views choose what to
/// show, and the copy is theirs.
package struct SyncStatus: Equatable, Sendable {
    enum Account: Equatable, Sendable {
        /// The library's own iCloud account is signed in.
        case bound
        case other
        /// Nobody is signed in, or a check runs: the device services know which.
        case unverified
    }

    /// How long a listed version may be missing after an applied fetch before the person is told.
    static let missingWait: TimeInterval = 10 * 60

    var account: Account
    /// Why the last fetch failed; nil once one succeeded. `zoneMissing` means that the library is gone from iCloud, and is said
    /// until then, whatever fails next. `notResponding` means that sync stopped until the App restarts, or until the call
    /// returns after all. These two, and an account that is missing, are said whichever call finds them, a send included.
    var fetchFailure: SyncTransportError?
    /// A fetch or scan since the gate last opened has read everything.
    var hasFetched: Bool
    /// CloudKit refused the last save because the storage is full.
    var isOverQuota: Bool
    /// The last fetches timed out before a page arrived, so the next one gets longer.
    var isSlow: Bool
    /// When a complete fetch was last applied, also by an earlier run of the App.
    package var lastSync: Date?
    /// Why content is held back in both directions; nil while it flows. With a fork the person has to choose
    /// (`SyncCoordinator.openForks`), and any other ends by itself.
    var freeze: SyncFreezeReason?
    /// The chain goes on in a format that only an update reads, so this Mac sends nothing.
    var needsNewerVersion: Bool
    /// The item records and versions that only an update reads.
    var newerFormatCount: Int
    /// The records that did not open or verify, but for those the person ignored.
    var setAsideCount: Int
    /// The records that stay staged because the chain may still explain them, and are not set aside.
    var undecidedCount: Int
    /// The records whose apply has failed so often that nothing waits for them any more, by name.
    var failing: [String]
    /// The versions held here that failed when they were last offered again.
    var failedOfferCount: Int
    /// The credentials, groups and branches whose own row does not open.
    var unreadableItems: [SyncUnreadableRecord]
    /// The members of which the last head does not open, by admission.
    var unreadableHeads: [SyncDigest]
    /// The items with a version held here whose row does not open, which the person can decide only once it is held anew.
    var unreadableHolds: [SyncID]
    /// The departures whose Credentials to Change do not open. The list says so too, also without a library.
    var unreadableDepartureCount: Int
    /// The Keychain counter mark does not open, so this Mac sends nothing until sync ends here or its identity is reset.
    var isCounterMarkRefused: Bool
    /// The last items could not be applied, or not to their end: the storage failed.
    var isStorageFailing: Bool
    /// The credentials, groups and branches with something that CloudKit has not confirmed yet.
    package var waitingCount: Int
    /// The records that CloudKit lost or returns in an older state, and that this Mac is to save again. They hold no change of
    /// its own.
    var repairCount: Int
    /// Those that were damaged again after a repair and its hour: the library does not keep its records.
    var repeatedRepairCount: Int
    /// The current members, by admission, of which no head shows the newest epoch yet: each may still write under an older one.
    var membersBehind: Set<SyncDigest>
    /// How many of the library's item records are still under an older epoch than the newest, so that a Mac which left or was
    /// removed could read them.
    var olderEpochCount: Int
    /// How many of the library's credentials and groups CloudKit has, and how many there are: the progress of the upload
    /// after founding.
    var confirmedCount: Int
    var itemCount: Int
    /// The credentials whose newest change goes nowhere by itself, by credential ID, and why.
    var notSynced: [String: SyncNotSyncedReason]
    /// The rows of the send queue that do not open. What they held is not sent.
    var unreadableSendCount: Int
    /// A version could not be built, so a change stays here until the next try.
    var isBuildFailing: Bool
    /// The members, and the Macs that left with a final head, with changes that have not arrived, by admission: their last
    /// head lists a version that is still not here ten minutes after an applied fetch of this run. It says nothing while
    /// something that was fetched is not processed yet, and it never means that anything was deleted.
    var missingChanges: Set<SyncDigest>
    /// The recovery key that is set; nil without one.
    var recoveryKey: SyncRecoveryKeyStatus?
    /// The library from which this Mac was restored, once iCloud no longer needs it: the person may delete it or keep it.
    var restoredLibrary: SyncRestoredLibrary?
    /// The chain was followed in this run of the App. Before that nobody knows whether a key is set.
    var followsChain = true
}
