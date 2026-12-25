import AskKeyDevices
import Foundation
import GRDB

/// An opened `SyncItem` record as the receiver hands it to the Vault: the version, the epoch
/// that wraps it, and the record's opaque CloudKit system fields.
package struct SyncInboundItem: Equatable, Sendable {
    package let version: SyncItemVersion
    package let wrapEpoch: UInt32
    package let systemFields: Data?

    package init(version: SyncItemVersion, wrapEpoch: UInt32, systemFields: Data? = nil) {
        self.version = version
        self.wrapEpoch = wrapEpoch
        self.systemFields = systemFields
    }
}

/// A version this Mac keeps for an item: its exact signed bytes, the epoch that wrapped it,
/// and the system fields of the record that carried it (credential-sync spec → Local storage).
package struct SyncStoredVersion: Codable, Equatable, Sendable {
    package let bytes: Data
    package var wrapEpoch: UInt32
    package var systemFields: Data?

    package init(_ item: SyncInboundItem) {
        bytes = item.version.bytes
        wrapEpoch = item.wrapEpoch
        systemFields = item.systemFields
    }

    /// The parsed version; stored bytes that no longer parse are refused, never read.
    package func version() throws -> SyncItemVersion {
        guard let version = try? SyncItemVersion(bytes: bytes) else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        return version
    }
}

/// A `sync_records` row by item: a credential bound or not (a deletion marker, a mapping
/// kept after a permanent deletion), a group, or a branch, which binds no credential.
struct SyncItemRecord {
    let itemID: SyncID
    let kind: SyncItemKind
    var credentialID: String?
    var payload: SyncRecordPayload

    init(itemID: SyncID, kind: SyncItemKind, credentialID: String? = nil, payload: SyncRecordPayload = .init()) {
        self.itemID = itemID
        self.kind = kind
        self.credentialID = credentialID
        self.payload = payload
    }

    /// Makes `item` the applied version, keeping the one it replaces as the fallback when
    /// another admission wrote it; otherwise the earlier fallback stays.
    mutating func apply(_ item: SyncInboundItem) throws { try apply(item, seen: item.version.vector) }

    /// `seen` is what its writer took in: for a version of this Mac's own, less than its vector says, which names a new
    /// entry whatever it was built on; nil for nothing.
    mutating func apply(_ item: SyncInboundItem, seen: SyncVersionVector?) throws {
        if let replaced = payload.applied, try replaced.version().writerAdmission != item.version.writerAdmission {
            payload.fallback = replaced
        }
        payload.applied = SyncStoredVersion(item)
        if payload.server == nil { payload.server = SyncServerRecord(item) }
        _ = awaitsResolution(after: item.version, seen: seen)
    }

    /// Whether a cleanup here closed a branch that a version which took in `seen` did not decide
    /// (`SyncRecordPayload.awaitedResolution`). The marker clears once such a version dominates the branch, and once the
    /// resolution that closed it, or a successor of that, is here: from then on, what this Mac publishes over it says
    /// more than the branch did. A marker that does not read stays, so the Hide intent waits.
    mutating func awaitsResolution(after version: SyncItemVersion, seen: SyncVersionVector?) -> Bool {
        guard let awaited = payload.awaitedResolution else { return false }
        if let seen, let branch = try? awaited.vector(), seen.covers(branch) {
            (payload.awaitedResolution, payload.awaitedCleanups) = (nil, nil)
            return false
        }
        if var cleanups = payload.awaitedCleanups {
            cleanups.removeAll { $0.follows(version, seen: seen) }
            payload.awaitedCleanups = cleanups
            if cleanups.isEmpty { (payload.awaitedResolution, payload.awaitedCleanups) = (nil, nil) }
        }
        return payload.awaitedResolution != nil
    }
}

/// A `sync_records` row that does not open, by its plaintext columns. What arrives for its item fails, and a departure,
/// a remote Hide or a conflict no longer reaches its credential, which keeps the permission stored in its own row.
package struct SyncUnreadableRecord: Equatable, Sendable {
    /// Nil when even that column holds no item ID.
    package let itemID: SyncID?
    package let credentialID: String?
}

extension SyncTables {
    func itemRecord(_ itemID: SyncID) throws -> SyncItemRecord? {
        try row(.records, where: ["item_id": itemID.rawValue]).map(Self.itemRecord)
    }

    /// The record bound to this credential, a kept mapping included.
    func itemRecord(credentialID: String) throws -> SyncItemRecord? {
        try row(.records, where: ["credential_id": credentialID]).map(Self.itemRecord)
    }

    /// Every record of `kind`, in key order. One row that does not open refuses them all, so nothing that a pass runs
    /// uses this.
    func itemRecords(kind: SyncItemKind) throws -> [SyncItemRecord] {
        try rows(.records, where: ["kind": Int64(kind.rawValue)]).map(Self.itemRecord)
    }

    /// Every record of `kind` that opens, in key order, for the scans of a pass: a row that does not open concerns its
    /// own item alone.
    func readableRecords(kind: SyncItemKind) throws -> [SyncItemRecord] { try scannedRecords(kind: kind).readable }

    /// The records of `kind`, or of every kind, that open, and those that do not.
    func scannedRecords(kind: SyncItemKind? = nil) throws -> (readable: [SyncItemRecord], refused: [SyncUnreadableRecord]) {
        var readable: [SyncItemRecord] = []
        var refused: [SyncUnreadableRecord] = []
        for scanned in try scannedRows(.records, where: kind.map { ["kind": Int64($0.rawValue)] } ?? [:]) {
            if let row = scanned.opened, let record = try ifReadable({ try Self.itemRecord(row) }) {
                readable.append(record)
            } else {
                refused.append(.init(itemID: Data.fromDatabaseValue(scanned.columns[0]).flatMap(SyncID.init(rawValue:)),
                                     credentialID: String.fromDatabaseValue(scanned.columns[2])))
            }
        }
        return (readable, refused)
    }

    /// The item of every record, for a pass that opens them one at a time: a row may hold a version of 32 MiB, and more of
    /// them in its conflicts.
    func recordedItems() throws -> [SyncID] {
        try Data.fetchAll(db, sql: #"SELECT "item_id" FROM "sync_records""#).compactMap(SyncID.init(rawValue:))
    }

    /// The branch rows whose applied version, or for a branch built here and not yet confirmed whose built
    /// version, names `origin`. One that does not say, because what was built for it does not open, is passed over.
    func branchRecords(origin: SyncID) throws -> [SyncItemRecord] {
        try readableRecords(kind: .branch).filter { branch in try ifReadable { try branchOrigin(branch) } == origin }
    }

    /// The original a branch record belongs to: its applied version's, else its version built here, else the
    /// one kept on the record when that version retired.
    func branchOrigin(_ record: SyncItemRecord) throws -> SyncID? {
        if let applied = try record.payload.applied?.version() { return applied.originID }
        if let built = try builtVersion(record.itemID)?.value.version() { return built.originID }
        return try record.payload.origin.map {
            guard let origin = SyncID(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue) }
            return origin
        }
    }

    func save(_ record: SyncItemRecord) throws {
        try save(.records, [record.itemID.rawValue, Int64(record.kind.rawValue), record.credentialID],
                 payload: try record.payload.encoded())
    }

    private static func itemRecord(_ row: SyncStoredRow) throws -> SyncItemRecord {
        guard case .blob(let rawID) = row.columns[0].storage, let itemID = SyncID(rawValue: rawID),
              case .int64(let rawKind) = row.columns[1].storage,
              let kind = UInt8(exactly: rawKind).flatMap(SyncItemKind.init(rawValue:)),
              let payload = try? SyncRecordPayload(encoded: row.payload) else {
            throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        var credentialID: String?
        switch row.columns[2].storage {
        case .null: credentialID = nil
        case .string(let id): credentialID = id
        default: throw SyncStorageError.rowRefused(table: SyncTable.records.rawValue)
        }
        return SyncItemRecord(itemID: itemID, kind: kind, credentialID: credentialID, payload: payload)
    }
}

// MARK: Held arrivals

/// Why an arrival sits in `sync_held` (credential-sync spec → Local storage).
package enum SyncHeldReason: Int64, Sendable {
    /// A version from an ended admission that is not eligible.
    case endedAdmission = 1
    /// A content format above this reader's, held unapplied.
    case newerFormat = 2
    /// An arrival whose name another credential here holds.
    case collision = 3
}

/// A held arrival and whether the person decided it. Once decided, the same digest arriving
/// again is ignored. A row stored before decisions were recorded reads as having none.
package struct SyncHeldArrival: Codable, Equatable, Sendable {
    package var version: SyncStoredVersion
    package var decided: Bool
    /// What decided it (`HeldModel.swift`).
    package var decision: SyncHeldDecision?
    /// The base its covering version builds on, once decided by Keep or Discard.
    package var covering: SyncVersionReference?

    package init(version: SyncStoredVersion, decided: Bool = false) {
        self.version = version
        self.decided = decided
    }
}

extension SyncTables {
    func heldArrival(itemID: SyncID, digest: SyncDigest) throws -> (reason: SyncHeldReason, arrival: SyncHeldArrival)? {
        guard let row = try row(.held, where: ["item_id": itemID.rawValue, "digest": digest.rawValue]) else { return nil }
        guard case .int64(let raw) = row.columns[2].storage, let reason = SyncHeldReason(rawValue: raw),
              let held = try? PropertyListDecoder().decode(SyncHeldArrival.self, from: row.payload) else {
            throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue)
        }
        return (reason, held)
    }

    func hold(_ item: SyncInboundItem, reason: SyncHeldReason) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.held, [item.version.itemID.rawValue, item.version.digest.rawValue, reason.rawValue],
                 payload: try encoder.encode(SyncHeldArrival(version: SyncStoredVersion(item))))
    }

    /// The digests of undecided holds from ended admissions on `itemID` or on a branch whose
    /// origin it is: the holds a credential bound to that item must carry.
    func undecidedHolds(on itemID: SyncID) throws -> [Data] {
        try heldRows(reason: .endedAdmission).compactMap { row in
            let version = try row.version
            guard !row.arrival.decided, version.itemID == itemID || version.originID == itemID else { return nil }
            return version.digest.rawValue
        }
    }

    /// Every version held from an ended admission. Exclusions are final, so these are what
    /// `SyncEligibility` takes as `departureExclusions`. The columns say so in plaintext, so a row that does not open
    /// still excludes its version.
    package func heldDigests() throws -> Set<SyncDigest> {
        Set(try scannedRows(.held, where: ["reason": SyncHeldReason.endedAdmission.rawValue]).compactMap {
            Data.fromDatabaseValue($0.columns[1]).flatMap(SyncDigest.init(rawValue:))
        })
    }
}
