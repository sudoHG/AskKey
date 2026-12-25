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
    /// How long an upload that reached its deadline waits: another try soon would only take the time of everything else.
    static let uploadInterval: TimeInterval = 3_600

    /// What waits for the next scheduled fetch.
    enum Rest: Hashable {
        /// A version whose last send had no answer, or that met too much.
        case version(SyncDigest)
        case head
        /// CloudKit refused the last save because the storage is full, so nothing more is tried.
        case storage
        /// How often this version, or nil for the head, has met something else.
        case meetings(SyncDigest?)
        case recordLimit
        /// The look for what a read of the whole zone did not name (`Repair.swift`).
        case unnamed
        /// The deletion of a replaced recovery envelope (`RecoveryKeyEnvelopes.swift`).
        case deletion(SyncDigest)
    }

    /// Each with how many fetches had been asked for when it began (`ask`).
    private var resting: [Rest: Int] = [:]
    private var asked = 0
    /// When a fetch last let what rests go again.
    private var offeredAt: Date?
    private var meetings: [SyncDigest?: Int] = [:]
    /// The versions whose last send ended without an answer, so that CloudKit may have them or not.
    private(set) var unanswered: [SyncID: (digest: SyncDigest, error: SyncTransportError)] = [:]
    /// The versions whose upload reached its deadline, and when each may be tried again.
    private var late: [SyncDigest: Date] = [:]
    /// The versions whose last send made room for another one. They go after the others of their class.
    private var yielded = Set<SyncDigest>()
    /// The batch that the transport has now (`SendRunning.swift`).
    var running: SyncRunningSend?
    /// What ended the fetch that ran needs one before it is sent.
    var hasCutFetch = false
    /// The most records of a batch: half as many as in the last one that CloudKit refused for its size.
    private(set) var recordLimit = SyncOutboundBatch.maximumRecordCount
    /// CloudKit refused the last save because the storage is full.
    private(set) var isOverQuota = false
    var isOutOfSpace: Bool { resting[.storage] != nil }
    /// The first item that could not be built in the last turn.
    var buildFailure: (any Error)?
    /// The item records to repair or rewrap that were not handed over yet, as found after the last pass over the items; nil
    /// after a new one, and when they are to be looked for again (`Repair.swift`).
    var repairs: [SyncQueuedSend]?
    /// What the last read of the whole zone did not name.
    var unnamed: [SyncRecordName] = []
    /// As many of them as one call takes.
    var nextUnnamed: [SyncRecordName] { Array(unnamed.prefix(SyncOutboundBatch.maximumRecordCount)) }
    var looksForUnnamed: Bool { !unnamed.isEmpty && resting[.unnamed] == nil }

    /// When this Mac last tried to send a head, whatever became of it, and the statement that waited for that one. Nil lets
    /// the next one go at once.
    var lastHead: (time: Date, awaitedBy: SyncDigest?)?
    var isHeadResting: Bool { resting[.head] != nil }
    /// What the server said last about this Mac's head record, where that is not what `sync_heads` has: the system fields
    /// of an older head that it returned, or nil for no record.
    private(set) var headFields: Data??
    /// When something that is due may go at the earliest, if that is what ended the cycle.
    var next: Date?

    func mayOffer(_ send: SyncQueuedSend, at now: Date) -> Bool {
        resting[.version(send.digest)] == nil && late[send.digest].map { now >= $0 } ?? true
    }

    /// Whether its upload has reached its deadline, also once it may be tried again.
    func isLate(_ send: SyncQueuedSend) -> Bool { late[send.digest] != nil }

    func mayDelete(_ envelope: SyncDigest) -> Bool { resting[.deletion(envelope)] == nil }

    /// `queue`, which is by class and size, with the versions that made room after the others of their class and kind, and
    /// the repairs after both. The rewraps go after all else of their class, uploads too, because a large library sends all
    /// of its own again.
    func ordered(_ queue: [SyncQueuedSend]) -> [SyncQueuedSend] {
        func place(_ index: Int) -> (Int, Int, Int, Int, Int) {
            let send = queue[index], isLast = send.isRepair && !send.isRewrap
            return (send.restricts ? 0 : 1, send.isRewrap ? 1 : 0, send.usesAsset ? 1 : 0, isLast ? 2 : yielded.contains(send.digest) ? 1 : 0, index)
        }
        return queue.indices.sorted { place($0) < place($1) }.map { queue[$0] }
    }

    /// A fetch is asked for, and waits for its turn. The number it gets says what began to rest before that.
    mutating func ask() -> Int {
        asked += 1
        return asked
    }

    /// The complete fetch `number` has ended: what it did not bring may be offered again, if it began to rest before the
    /// fetch was asked for. A send can take twice as long as a scheduled fetch takes to come, so one is often waiting when
    /// it ends, and would let that version go again before all the others, time after time.
    ///
    /// Every fetch puts the scheduled one off, so the one before a send counts as such once five minutes have passed.
    /// Changes that keep coming would otherwise keep a version waiting for good, and that may be a Hide.
    mutating func offerAgain(after number: Int, at now: Date, isScheduled: Bool) {
        guard isScheduled || offeredAt.map({ now >= $0 + SyncSchedule.interval }) ?? true else { return }
        offeredAt = now
        resting = resting.filter { $0.value >= number }
        meetings = meetings.filter { resting[.meetings($0.key)] != nil }
        if meetings[nil] == nil { headFields = nil }
        if resting[.recordLimit] == nil { recordLimit = SyncOutboundBatch.maximumRecordCount }
    }

    mutating func noteSaved() { (isOverQuota, resting[.storage]) = (false, nil) }
    mutating func noteFullStorage() {
        isOverQuota = true
        begin(.storage)
    }

    mutating func confirm(_ send: SyncQueuedSend) {
        unanswered[send.itemID] = nil
        meetings[send.digest] = nil
        (late[send.digest], _) = (nil, yielded.remove(send.digest))
    }

    mutating func begin(_ rest: Rest) { resting[rest] = asked }

    /// It was sent, and CloudKit may have it or not. `hasYielded` says that it was cancelled for something else, which costs
    /// it only its place in the queue.
    mutating func leaveUnanswered(_ send: SyncQueuedSend, _ error: SyncTransportError, hasYielded: Bool = false, at now: Date) {
        unanswered[send.itemID] = (send.digest, error)
        yielded.remove(send.digest)
        if hasYielded {
            yielded.insert(send.digest)
        } else if error == .timedOut, send.usesAsset {
            late[send.digest] = now + Self.uploadInterval
        } else {
            rest(send)
        }
    }

    mutating func rest(_ send: SyncQueuedSend) { begin(.version(send.digest)) }
    mutating func restHead() { begin(.head) }

    /// The version met another record than it expected, or none.
    mutating func meet(_ send: SyncQueuedSend) {
        if countMeeting(of: send.digest) >= Self.meetingLimit { rest(send) }
    }

    private mutating func countMeeting(of digest: SyncDigest?) -> Int {
        meetings[digest, default: 0] += 1
        begin(.meetings(digest))
        return meetings[digest, default: 0]
    }

    /// An earlier one that was lost holds the next one back no longer.
    mutating func confirmHead() { (headFields, meetings[nil], resting[.head]) = (nil, nil, nil) }

    /// The server has another head record of this Mac's than the one to replace, or none. A fresh head goes over it.
    mutating func meetHead(leaving fields: Data?) {
        headFields = .some(fields)
        if countMeeting(of: nil) < Self.meetingLimit { lastHead = nil } else { restHead() }
    }

    /// A batch of `count` records was refused for its size. Once it is found that one record alone was too large, the
    /// others may go together again.
    mutating func halve(_ count: Int) {
        recordLimit = count > 1 ? count / 2 : SyncOutboundBatch.maximumRecordCount
        begin(.recordLimit)
    }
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
