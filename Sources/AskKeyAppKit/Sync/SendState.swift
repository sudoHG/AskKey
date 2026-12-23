import AskKeyDevices
import AskKeyVault
import Foundation

/// What this Mac may send of its items now.
enum SyncSendScope: Equatable {
    /// Every version, and its head.
    case everything
    /// A frozen Mac's: restriction-only versions, and nothing else (credential-sync spec → Freeze and branch choice).
    case restrictions
}

/// What the send cycle keeps between two batches. None of it is stored, so a relaunch offers everything once more; what
/// must outlive this run is in the rows (`SyncBuiltVersion`).
struct SyncSendState {
    /// How often one version may meet something else on the server than it expected before it waits for the next
    /// scheduled fetch. A server that keeps doing that would keep the cycle busy otherwise.
    static let meetingLimit = 3
    /// The least time between two heads.
    static let headInterval: TimeInterval = 60

    /// The versions whose last send ended without an answer, so that CloudKit may have them or not.
    private(set) var unanswered: [SyncID: (digest: SyncDigest, error: SyncTransportError)] = [:]
    /// Those, and the ones that met too much: they are not offered again before the next scheduled fetch.
    private var resting = Set<SyncDigest>()
    /// When a fetch last let them go again.
    private var offeredAt: Date?
    private var meetings: [SyncDigest: Int] = [:]
    /// The most records of a batch: half as many as in the last one that CloudKit refused for its size.
    private(set) var recordLimit = SyncOutboundBatch.maximumRecordCount
    /// CloudKit refused the last save because the storage is full.
    private(set) var isOverQuota = false
    /// It did since the last scheduled fetch, so nothing more is tried.
    private(set) var isOutOfSpace = false
    /// The first item that could not be built in the last turn.
    var buildFailure: (any Error)?

    /// When this Mac last sent a head, whatever became of it. Nil lets the next one go at once.
    var lastHead: Date?
    /// The last head was not saved. A fresh one goes out after the next scheduled fetch.
    var isHeadResting = false
    private var headMeetings = 0
    /// What the server said last about this Mac's head record, where that is not what `sync_heads` has: the system fields
    /// of an older head that it returned, or nil for no record.
    private(set) var headFields: Data??
    /// When something that is due may go at the earliest, if that is what ended the cycle.
    var next: Date?

    func mayOffer(_ send: SyncQueuedSend) -> Bool { !resting.contains(send.digest) }

    /// A complete fetch has ended: what it did not bring may be offered again. Every fetch puts the scheduled one off, so
    /// the one before a send counts as such once five minutes have passed. Changes that keep coming would otherwise keep
    /// a version waiting for good, and that may be a Hide.
    mutating func offerAgain(at now: Date, isScheduled: Bool) {
        guard isScheduled || offeredAt.map({ now >= $0 + SyncSchedule.interval }) ?? true else { return }
        offeredAt = now
        (resting, meetings, isOutOfSpace, isHeadResting, headMeetings) = ([], [:], false, false, 0)
        recordLimit = SyncOutboundBatch.maximumRecordCount
    }

    mutating func noteSaved() { (isOverQuota, isOutOfSpace) = (false, false) }
    mutating func noteFullStorage() { (isOverQuota, isOutOfSpace) = (true, true) }

    mutating func confirm(_ send: SyncQueuedSend) {
        unanswered[send.itemID] = nil
        meetings[send.digest] = nil
    }

    mutating func leaveUnanswered(_ send: SyncQueuedSend, _ error: SyncTransportError) {
        unanswered[send.itemID] = (send.digest, error)
        resting.insert(send.digest)
    }

    /// The version met another record than it expected, or none.
    mutating func meet(_ send: SyncQueuedSend) {
        meetings[send.digest, default: 0] += 1
        if meetings[send.digest, default: 0] >= Self.meetingLimit { resting.insert(send.digest) }
    }

    mutating func confirmHead() { (headFields, headMeetings) = (nil, 0) }

    /// The server has another head record of this Mac's than the one to replace, or none. A fresh head goes over it.
    mutating func meetHead(leaving fields: Data?) {
        (headFields, headMeetings) = (.some(fields), headMeetings + 1)
        if headMeetings < Self.meetingLimit { lastHead = nil } else { isHeadResting = true }
    }

    /// A batch of `count` records was refused for its size. Once it is found that one record alone was too large, the
    /// others may go together again.
    mutating func halve(_ count: Int) { recordLimit = count > 1 ? count / 2 : SyncOutboundBatch.maximumRecordCount }
}

extension SyncCoordinator {
    /// When content may be sent (credential-sync spec → Sending → Before every send): the last fetch is applied, nothing is
    /// frozen, the chain allows building, and the account, the zone and the storage allow it. The account and the zone are
    /// in `isApplied`: a call that finds either missing ends the completeness it rests on. Nil when nothing may be sent.
    var sendScope: SyncSendScope? {
        guard isApplied, pass?.allowsBuilding == true, !sending.isOutOfSpace else { return nil }
        return isFrozen ? .restrictions : .everything
    }

    /// The status's reasons, with the versions whose last send timed out. A reason from the rows says more.
    func notSynced(_ sends: SyncOutboundStatus) throws -> [String: SyncNotSyncedReason] {
        // A fetch may have confirmed it since, and what waits now is another.
        let late = try sending.unanswered.filter { itemID, last in
            try last.error == .timedOut && sends.waiting.contains(itemID) && vault.syncBuiltVersion(itemID: itemID, digest: last.digest) != nil
        }
        return try vault.syncCredentialIDs(of: Array(late.keys)).reduce(into: sends.notSynced) { $0[$1] = $0[$1] ?? .timedOut }
    }

    /// When a cycle has something to do that it may not do yet.
    var nextSend: Date? { sending.next }
}
