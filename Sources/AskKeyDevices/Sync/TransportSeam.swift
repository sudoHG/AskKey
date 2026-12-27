import Foundation

/// Carries sealed sync records between this Mac and the account's private database
/// (credential-sync spec → Transport seam). `zone` is the library whose zone is meant.
///
/// A transport is created with the transport state its sink last committed, or none. By itself it
/// repeats only a call that changes nothing the second time, at once and once, after the connection
/// was lost. Each engine call or plain operation it makes has a deadline of 600 s of awake time.
/// What arrives after the deadline, after a cancel or after `permit` went stale is dropped, whatever
/// the server did, and the call ends with `timedOut`, `cancelled` or `stalePermit`. The coordinator
/// runs one `fetch` or `send` at a time. Nothing a transport returns is trusted until its reader has
/// opened and verified it.
public protocol SyncTransport: Sendable {
    /// Hands every change since the last committed transport state to `sink`. Returns only from a
    /// complete fetch: every page up to the server's current state staged, and the last transport
    /// state committed. Any error means an incomplete fetch, which keeps the pages it committed.
    /// An expired change token restarts inside the call and reads the whole zone, which reports no
    /// deletions from before the restart: `SyncFetchExtent` says so. `limit` is the deadline, longer
    /// than the standard one after a fetch that timed out without committing a page.
    @discardableResult
    func fetch(zone: SyncID, permit: SyncPermit, limit: Duration,
               sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent

    /// Sends one batch, in one call with one deadline. Returns one outcome for every record the
    /// batch names, and they are final. A call that failed as a whole is reported in each of them.
    /// A record that `failed` may still have reached the server.
    ///
    /// A statement batch sent before the transport's first `fetch` of that library goes out as a
    /// plain operation, without an engine: the founder's Found, and the Leave of a joining Mac that
    /// cancels. A member always fetches before it sends.
    func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome]

    /// The records with these names. A name the server says has no record is left out.
    func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                      permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord]

    /// Those of these names of which the server says that it has no record. The names are distinct, and no more than a batch
    /// takes. It asks for no field, so it costs little whatever the records hold. A name without an answer of its own is
    /// not among them.
    func missingRecords(named names: [SyncRecordName], zone: SyncID,
                        permit: SyncPermit) async throws(SyncTransportError) -> Set<SyncRecordName>

    /// Stages the whole zone page by page, without a transport state. Returns only once every page
    /// was read, with the records that CloudKit could not hand over, which are left out of their
    /// pages: without any, the scan is complete, and otherwise its caller decides. It throws when
    /// its change token expires. A new scan needs a cleared stage: what this one staged stays, and
    /// may be gone from the server.
    /// `limit` is as for `fetch`, for each of the scan's operations. A caller with a `SyncPermit`
    /// passes its `accountPermit`.
    func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                  sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord]

    /// Succeeds, changing nothing, when the zone exists.
    func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError)

    /// A zone that is already gone counts as deleted.
    func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError)

    /// The libraries that have a zone in the account.
    func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID]

    /// Cancels every running call. Each ends with `cancelled`, at most 10 s later, unless it
    /// finished first. This takes the gate lock, as cancelling the calling task does. Never do
    /// either while holding a storage lock that a sink takes, for example inside a write transaction.
    func cancelAll()

    /// Returns once a call that was given up, and for which others are refused with `notResponding`, has returned after all, so
    /// at once if there is none. It may never return.
    func stuckCallReturned() async
}

/// What a complete fetch has read.
public enum SyncFetchExtent: Equatable, Sendable {
    /// What changed since the last committed transport state. So does a fetch that goes on where an
    /// earlier one ended before it had read the whole zone.
    case changes
    /// The whole zone, from no transport state to the server's current state, in this call alone.
    /// `named` has every name that a page of that read had. A record that is not among them may be
    /// gone, or may have come since. The read may also have left out one that this Mac saved itself.
    case wholeZone(named: Set<String>)
}

public extension SyncTransport {
    @discardableResult
    func fetch(zone: SyncID, permit: SyncPermit, sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent {
        try await fetch(zone: zone, permit: permit, limit: SyncTransportDeadline.standard, sink: sink)
    }

    func scanZone(zone: SyncID, permit: SyncAccountPermit, sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord] {
        try await scanZone(zone: zone, permit: permit, limit: SyncTransportDeadline.standard, sink: sink)
    }
}

/// Takes what a fetch or scan reads. If a call throws, the transport drops the rest of the fetch, and
/// the next fetch delivers it again from the last committed state. A transport state can also come
/// between calls, unless the last call ended early.
///
/// The transport makes each call under the permit's gate lock, which device storage and phone
/// approvals take too. Keep it to one short storage transaction, and never take the agent's
/// exclusive change inside it: a local change that holds that one can be waiting for the gate.
///
/// An object, which its owner keeps: a transport holds it weakly between calls.
public protocol SyncInboundSink: AnyObject, Sendable {
    /// Commits the page in one transaction. A page arrives again if the transport state that covers
    /// it was not committed.
    func stage(_ page: SyncInboundPage) throws
    /// Commits a transport state that covers only pages already staged.
    func saveTransportState(_ state: Data) throws
}

public struct SyncInboundPage: Equatable, Sendable {
    public var records: [SyncFetchedRecord]
    /// The names of deleted records, as received.
    public var deletions: [String]

    public init(records: [SyncFetchedRecord], deletions: [String] = []) {
        self.records = records
        self.deletions = deletions
    }
}

extension SyncInboundPage {
    /// The names of its records, the deleted ones included.
    package var names: [String] { records.map(\.name) + deletions }
}

/// A record of the zone that a scan could not read, by the name that the server gives it.
public struct SyncUnreadRecord: Equatable, Sendable {
    public let name: String
    public let error: SyncTransportError

    public init(name: String, error: SyncTransportError) { (self.name, self.error) = (name, error) }
}

/// A record as the server returned it, not yet opened. Every field is the server's claim.
public struct SyncFetchedRecord: Equatable, Sendable {
    public var type: SyncRecordType
    /// As received, so that a record without a valid name can still be set aside.
    public var name: String
    /// 0, which every reader refuses, when the record has none.
    public var formatVersion: Int64
    public var epoch: Int64
    /// The sealed bytes, from the field or the asset. Nil when the record has both or neither, or
    /// an asset over `SyncSealing.maximumSealedCount(for:)`, which is never read.
    public var body: Data?
    public var envelopes: Data?
    public var enrollmentTag: Data?
    /// Opaque, with the record's change tag: what a save that replaces this record passes back.
    public var systemFields: Data

    public init(type: SyncRecordType, name: String, formatVersion: Int64, epoch: Int64, body: Data?,
                envelopes: Data? = nil, enrollmentTag: Data? = nil, systemFields: Data) {
        self.type = type
        self.name = name
        self.formatVersion = formatVersion
        self.epoch = epoch
        self.body = body
        self.envelopes = envelopes
        self.enrollmentTag = enrollmentTag
        self.systemFields = systemFields
    }

    /// The parsed name, or nil when it is not canonical or belongs to another record type.
    public var recordName: SyncRecordName? {
        guard let parsed = SyncRecordName(text: name), parsed.recordType == type else { return nil }
        return parsed
    }
}

/// A record to save, in the current format. The transport puts a body over
/// `SyncSealing.assetThreshold` into an asset.
public struct SyncOutboundRecord: Equatable, Sendable {
    public let name: SyncRecordName
    /// The wrap epoch of an item or head, 0 for every other record.
    public let epoch: UInt32
    public let body: Data
    public let envelopes: Data?
    public let enrollmentTag: Data?
    /// The system fields of the server's record that this one replaces; nil creates the record.
    public let systemFields: Data?

    public init(name: SyncRecordName, epoch: UInt32, body: Data, envelopes: Data? = nil, enrollmentTag: Data? = nil,
                systemFields: Data?) {
        self.name = name
        self.epoch = epoch
        self.body = body
        self.envelopes = envelopes
        self.enrollmentTag = enrollmentTag
        self.systemFields = systemFields
    }
}

/// What one send carries. The queue factories keep a batch within its bounds and name each record
/// once.
public struct SyncOutboundBatch: Equatable, Sendable {
    public static let maximumRecordCount = 200
    /// The most `body` bytes that a batch holds outside assets.
    public static let maximumInlineByteCount = 1_000_000

    public let saves: [SyncOutboundRecord]
    public let deletions: [SyncRecordName]
    /// Saved whole or not at all, and never split.
    public let atomic: Bool

    private init(saves: [SyncOutboundRecord] = [], deletions: [SyncRecordName] = [], atomic: Bool = false) {
        self.saves = saves
        self.deletions = deletions
        self.atomic = atomic
    }

    /// The next batch of `queue`, in its order: as many records as fit the bounds, or one whose
    /// body goes into an asset, alone. It stops before a name it already has. Each record is saved
    /// or refused on its own. `saves` says which were taken; it is empty only for an empty queue.
    public static func records(from queue: some Sequence<SyncOutboundRecord>) -> SyncOutboundBatch {
        var saves: [SyncOutboundRecord] = []
        var names = Set<SyncRecordName>()
        var inlineByteCount = 0
        for record in queue {
            let usesAsset = SyncSealing.usesAsset(sealedCount: record.body.count)
            if usesAsset, saves.isEmpty { return SyncOutboundBatch(saves: [record]) }
            inlineByteCount += record.body.count
            guard !usesAsset, saves.count < maximumRecordCount, inlineByteCount <= maximumInlineByteCount,
                  names.insert(record.name).inserted else { break }
            saves.append(record)
        }
        return SyncOutboundBatch(saves: saves)
    }

    /// An append, atomic. When it is refused, the record at fault says why and the others are
    /// `failed(other)`; a tip that moved is `changedOnServer`.
    public static func statement(_ statement: SyncOutboundRecord, tip: SyncOutboundRecord,
                                 recoveryEnvelope: SyncOutboundRecord? = nil) -> SyncOutboundBatch {
        SyncOutboundBatch(saves: [tip, statement] + (recoveryEnvelope.map { [$0] } ?? []), atomic: true)
    }

    /// The next batch of superseded recovery envelopes, the only records a member deletes. It stops
    /// before one it already has.
    public static func deletions(from digests: [SyncDigest]) -> SyncOutboundBatch {
        var taken = Set<SyncDigest>()
        let next = digests.prefix(maximumRecordCount).prefix { taken.insert($0).inserted }
        return SyncOutboundBatch(deletions: next.map(SyncRecordName.recoveryEnvelope))
    }

    /// The outcomes of a call that ended with `error`: records already reported keep theirs, and
    /// the others are `failed(error)`.
    public func outcomes(reported: [SyncRecordName: SyncSendOutcome],
                         otherwise error: SyncTransportError) -> [SyncRecordName: SyncSendOutcome] {
        var outcomes: [SyncRecordName: SyncSendOutcome] = [:]
        for name in saves.map(\.name) + deletions { outcomes[name] = reported[name] ?? .failed(error) }
        return outcomes
    }
}

public enum SyncSendOutcome: Equatable, Sendable {
    /// Saved; the system fields are the ones to save against next.
    case saved(systemFields: Data)
    case deleted
    /// Not saved: the server holds another version than the one the save was to replace. This is
    /// that record as a fetch returns it, asset bytes included, with its latest system fields. If
    /// the transport cannot read it, the outcome is `failed`.
    case changedOnServer(SyncFetchedRecord)
    case failed(SyncTransportError)
}

public enum SyncTransportError: Error, Codable, Equatable, Sendable {
    case networkUnavailable
    /// The transport's own deadline passed.
    case timedOut
    /// Nothing was tried: an earlier fetch or send has still not returned, although it was
    /// cancelled, and its engine cannot be replaced until it does.
    case notResponding
    /// `cancelAll()` or the calling task's cancellation.
    case cancelled
    /// Signed out, or signed in to another account.
    case accountUnavailable
    case quotaExceeded
    case rateLimited(retryAfter: TimeInterval?)
    /// The library's zone does not exist, or no longer does.
    case zoneMissing
    /// The record that a save was to replace is gone. It can be saved again as a new one, without
    /// system fields.
    case recordMissing
    /// CloudKit refused the request for its size.
    case tooLarge
    /// The permit no longer holds, or is for another account or library.
    case stalePermit
    case other
}
