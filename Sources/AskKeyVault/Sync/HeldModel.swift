import AskKeyDevices
import Foundation
import GRDB

/// What decided a held arrival (credential-sync spec → Local storage: `sync_held` keeps "the decision and
/// covering version once made"; Holds).
package enum SyncHeldDecision: UInt8, Codable, Sendable {
    /// Its content is published as this Mac's version with a covering vector: a hold's Keep, or a collision kept
    /// under a name of its own.
    case keep = 1
    /// This Mac's newest eligible version of the item, its waiting send if any, or a tombstone, is published with
    /// a covering vector instead: a hold's Discard, a group's automatic one, or a collision's.
    case discard = 2
    /// An eligible version this Mac accepted dominates it.
    case covered = 3
}

/// What a send of a version built here waits on, after it met that record on the server (credential-sync spec
/// → Transport seam: "If the server's record is held or set aside, our send waits and is shown with it until
/// the person decides").
package enum SyncSendWait: Codable, Equatable, Sendable {
    /// A held version of the item, by digest: it waits until the hold is decided or covered.
    case held(digest: Data)
    /// A set-aside record, by name: it waits until the person chooses Ignore….
    case setAside(recordName: String)
}

/// What a Keep queues to publish as a branch of the original, under the branch's record name: the waiting change
/// a Keep turned into a branch (credential-sync spec → Holds: "with a waiting send, Keep turns the waiting change
/// into a branch") under a new branch item, or the content of this Mac's own branch Keep released, under that
/// branch's existing item (`releaseOrphanedOwnBranch`). Either is built once the kept version is, so it takes the
/// higher counter and stays concurrent with it. A branch that closes first retires its plan.
package struct SyncHeldPlan: Codable, Equatable, Sendable {
    package let originID: Data
    package let branchID: Data
    /// The content to publish, made explicit: a revision, or a deletion. For a waiting change, this Mac's change;
    /// for a released branch, the branch's content on the branch's own vector.
    package let waiting: SyncIntent
}

/// A `sync_held` row: its reason and the held arrival.
struct SyncHeldRow {
    let reason: SyncHeldReason
    var arrival: SyncHeldArrival

    var version: SyncItemVersion { get throws { try arrival.version.version() } }

    var item: SyncInboundItem {
        get throws {
            SyncInboundItem(version: try version, wrapEpoch: arrival.version.wrapEpoch,
                            systemFields: arrival.version.systemFields)
        }
    }
}

extension SyncTables {
    /// The held rows that open, or those of `reason` or of `itemID` among them, in key order. One that does not open is
    /// passed over, so that it never stops a pass: its digest stays excluded (`heldDigests`), and the version is held
    /// anew when it arrives again.
    func heldRows(reason: SyncHeldReason? = nil, on itemID: SyncID? = nil) throws -> [SyncHeldRow] {
        var filter: [String: DatabaseValueConvertible?] = [:]
        if let reason { filter["reason"] = reason.rawValue }
        if let itemID { filter["item_id"] = itemID.rawValue }
        return try scannedRows(.held, where: filter).compactMap { scanned in
            try scanned.opened.flatMap { row in try ifReadable { try Self.heldRow(row) } }
        }
    }

    /// The items of the held rows, or of those of `reason`, that `heldRows` passes over, in key order.
    func unreadableHolds(reason: SyncHeldReason? = nil) throws -> [SyncID] {
        let items = try scannedRows(.held, where: reason.map { ["reason": $0.rawValue] } ?? [:]).filter { scanned in
            try scanned.opened.flatMap { row in try ifReadable { try Self.heldRow(row) } } == nil
        }
        return Set(items.compactMap { Data.fromDatabaseValue($0.columns[0]).flatMap(SyncID.init(rawValue:)) }).sorted()
    }

    /// How many held rows of `reason` `heldRows` passes over.
    func unreadableHeldCount(reason: SyncHeldReason) throws -> Int {
        try scannedRows(.held, where: ["reason": reason.rawValue]).count { scanned in
            try scanned.opened.flatMap { row in try ifReadable { try Self.heldRow(row) } } == nil
        }
    }

    /// Why this version is held, by the plaintext columns, so also when its row does not open.
    func heldReason(itemID: SyncID, digest: SyncDigest) throws -> SyncHeldReason? {
        try scannedRows(.held, where: ["item_id": itemID.rawValue, "digest": digest.rawValue]).first
            .flatMap { Int64.fromDatabaseValue($0.columns[2]) }.flatMap(SyncHeldReason.init(rawValue:))
    }

    func heldRow(itemID: SyncID, digest: SyncDigest) throws -> SyncHeldRow? {
        try row(.held, where: ["item_id": itemID.rawValue, "digest": digest.rawValue]).map(Self.heldRow)
    }

    func saveHeld(_ row: SyncHeldRow) throws {
        let version = try row.version
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.held, [version.itemID.rawValue, version.digest.rawValue, row.reason.rawValue],
                 payload: try encoder.encode(row.arrival))
    }

    /// Marks a held arrival decided, with what decided it and the base its covering version builds on: the same
    /// digest arriving again is ignored.
    func decideHeld(itemID: SyncID, digest: SyncDigest, decision: SyncHeldDecision,
                    covering: SyncVersionReference? = nil) throws {
        guard var row = try heldRow(itemID: itemID, digest: digest) else { return }
        row.arrival.decided = true
        row.arrival.decision = decision
        row.arrival.covering = covering
        try saveHeld(row)
    }

    /// A held arrival offered again under a newer wrap epoch takes its wrap epoch and system fields, and under
    /// the same one any system fields it carries, as the wrapping rule refreshes an applied version (#457 Fable
    /// R1-6); under an older one nothing changes. Its decision stays, and so do the bytes that verified when it was held:
    /// the digest that finds the row says nothing about the signatures of this copy.
    func refreshHeldWrapping(_ item: SyncInboundItem) throws {
        guard var row = try ifReadable({ try heldRow(itemID: item.version.itemID, digest: item.version.digest) }) ?? nil
        else { return }
        var stored = row.arrival.version
        let newer = item.wrapEpoch > stored.wrapEpoch
        let fields = item.wrapEpoch == stored.wrapEpoch && item.systemFields != nil && item.systemFields != stored.systemFields
        guard newer || fields else { return }
        (stored.wrapEpoch, stored.systemFields) = (item.wrapEpoch, item.systemFields)
        row.arrival.version = stored
        try saveHeld(row)
    }

    /// Whether this version is held from an ended admission, decided or not: it is not eligible here, and only
    /// Keep re-signs its content.
    func isHeldFromEndedAdmission(_ version: SyncItemVersion) throws -> Bool {
        try heldReason(itemID: version.itemID, digest: version.digest) == .endedAdmission
    }

    /// Whether this version is held from an ended admission and not decided yet, as one whose row does not open counts.
    func isUndecidedHeld(_ version: SyncItemVersion) throws -> Bool {
        guard try isHeldFromEndedAdmission(version) else { return false }
        return try ifReadable { try heldRow(itemID: version.itemID, digest: version.digest)?.arrival.decided } != true
    }

    /// This Mac's newest eligible version of the record (credential-sync spec → Holds: "this Mac's newest
    /// eligible version"): its newest version, unless that is a version held from an ended admission, the
    /// withdrawn one, whose content only Keep re-signs; then its eligible fallback, or none. Every content
    /// lookup of this Mac's own goes through it (`ownCredentialObject`, `ownGroup`).
    func eligibleOwnVersion(_ record: SyncItemRecord) throws -> SyncItemVersion? {
        guard let own = try ownVersion(record) else { return nil }
        // A version built here from a change of only the permission or recycle state, restriction-only or not,
        // carries its applied version's content, so that one decides (Astra R2-1).
        var source = own
        if let built = try builtVersion(record.itemID)?.value, built.restrictionOnly || built.withoutRevision == true,
           try built.version().digest == own.digest, let applied = try record.payload.applied?.version() {
            source = applied
        }
        guard try isHeldFromEndedAdmission(source) else { return own }
        return try eligibleFallback(record)?.version()
    }

    /// The fallback a withdrawn version returns to: the version from before it, unless that one is held too.
    func eligibleFallback(_ record: SyncItemRecord) throws -> SyncStoredVersion? {
        guard let fallback = record.payload.fallback, try !isHeldFromEndedAdmission(try fallback.version()) else { return nil }
        return fallback
    }

    /// Whether another undecided hold of the item (for a branch, of its original) is its applied version: that
    /// withdrawn version is decided first, so no other decision on the item takes its content for this Mac's.
    func isBehindWithdrawal(_ version: SyncItemVersion) throws -> Bool {
        let side = version.kind == .branch ? version.originID : version.itemID
        guard let side, let applied = try itemRecord(side)?.payload.applied?.version(),
              applied.digest != version.digest else { return false }
        return try isUndecidedHeld(applied)
    }

    /// Whether the intent is a decision's covering version, which waits only for what `blocksCovering` names: a
    /// decision wrote it, or Discard moved a waiting change onto the covering base of the version it decided.
    func isCoveringIntent(_ intent: SyncIntent) throws -> Bool {
        if intent.decision != nil { return true }
        guard let base = intent.base, let item = SyncID(rawValue: intent.itemID), let digest = SyncDigest(rawValue: base.digest),
              let row = try ifReadable({ try heldRow(itemID: item, digest: digest) }) ?? nil, row.arrival.decided
        else { return false }
        return row.arrival.decision == .keep || row.arrival.decision == .discard
    }

    /// The accepted conflict side of `record`, still eligible, that dominates `version`, if any: a held version it
    /// dominates is covered, on arrival and at a departure alike (Astra R1-5, R1-8).
    func coveringConflictSide(_ record: SyncItemRecord?, of version: SyncItemVersion,
                              eligibility: SyncEligibility) throws -> SyncItemVersion? {
        for stored in record?.payload.conflicts ?? [] {
            let side = try stored.version()
            guard side.digest != version.digest, side.vector.compare(version.vector) == .dominates else { continue }
            if case .eligible = eligibility.verdict(for: side, wrapEpoch: stored.wrapEpoch) { return side }
        }
        return nil
    }

    /// This Mac's newest eligible version of `record` that dominates `version`, as covered arrivals are judged: a
    /// version it built that stands for its side (unless `countingBuilt` is false), its applied version or its
    /// fallback, each only while eligible.
    func coveringOwnVersion(_ record: SyncItemRecord?, of version: SyncItemVersion, eligibility: SyncEligibility,
                            countingBuilt: Bool = true) throws -> SyncItemVersion? {
        guard let record else { return nil }
        var candidates: [(version: SyncItemVersion, epoch: UInt32)] = []
        if countingBuilt, let built = try builtVersion(record.itemID)?.value, try ownVersion(record)?.digest == built.version().digest {
            candidates.append((try built.version(), built.epoch))
        }
        for stored in [record.payload.applied, record.payload.fallback].compactMap({ $0 }) {
            candidates.append((try stored.version(), stored.wrapEpoch))
        }
        for candidate in candidates where candidate.version.vector.compare(version.vector) == .dominates {
            if case .eligible = eligibility.verdict(for: candidate.version, wrapEpoch: candidate.epoch) {
                return candidate.version
            }
        }
        return nil
    }

    /// The undecided holds from ended admissions on the item itself, not on its branches.
    func undecidedHeld(on itemID: SyncID) throws -> [SyncHeldRow] {
        try heldRows(reason: .endedAdmission, on: itemID).filter { !$0.arrival.decided }
    }

    /// A covering vector's base (credential-sync spec → Holds): the pointwise maximum of the held versions and
    /// every version this Mac has of the record, its newest, a version it built and its pending intent's base.
    /// The build adds the fresh entry, so the covering version dominates each of them.
    func coveringBase(_ held: [SyncItemVersion], record: SyncItemRecord) throws -> SyncVersionReference {
        guard let first = held.first else { throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue) }
        var vector = first.vector
        for other in held.dropFirst() { vector = try vector.merged(with: other.vector) }
        if let own = try ownVersion(record) { vector = try vector.merged(with: own.vector) }
        if let built = try builtVersion(record.itemID)?.value.version() { vector = try vector.merged(with: built.vector) }
        if let base = try pendingIntent(record.itemID)?.value.base?.vector() { vector = try vector.merged(with: base) }
        return SyncVersionReference(digest: first.digest, vector: vector)
    }

    /// The Keep plan queued under the branch's record name.
    func heldPlan(branchID: SyncID) throws -> SyncQueued<SyncHeldPlan>? {
        try outbound(branchID).compactMap { row in row.value.held.map { SyncQueued(sequence: row.sequence, value: $0) } }
            .first
    }

    /// Every Keep plan, in queue order.
    func heldPlans() throws -> [SyncQueued<SyncHeldPlan>] {
        try outboundRows().compactMap { row in row.value.held.map { SyncQueued(sequence: row.sequence, value: $0) } }
    }

    func saveHeldPlan(_ plan: SyncHeldPlan) throws {
        guard let branch = SyncID(rawValue: plan.branchID) else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        try saveOutbound(SyncOutboundPayload(held: plan), branch)
    }

    private static func heldRow(_ row: SyncStoredRow) throws -> SyncHeldRow {
        guard case .int64(let raw) = row.columns[2].storage, let reason = SyncHeldReason(rawValue: raw),
              let held = try? PropertyListDecoder().decode(SyncHeldArrival.self, from: row.payload) else {
            throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue)
        }
        return SyncHeldRow(reason: reason, arrival: held)
    }
}
