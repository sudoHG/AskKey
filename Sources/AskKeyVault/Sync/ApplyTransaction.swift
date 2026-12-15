import AskKeyDevices
import Foundation
import GRDB

/// What applying one arrival did (credential-sync spec → Receiving, steps 4 and 6). The
/// receiver keeps `staged`, `restricted`, `awaitingOrigin`, `nameTaken` and `deferred`
/// arrivals staged and offers them again; every other outcome has processed the record.
package enum SyncApplyOutcome: Equatable, Sendable {
    /// It did not verify, or its content failed validation: set it aside.
    case setAside
    /// Covered, dominated, already decided, or the applied version's digest under the same
    /// wrap epoch.
    case ignored
    /// The applied version's digest under a newer wrap epoch: only the wrapping fields changed.
    case wrapRefreshed
    /// The applied version's digest under an older wrap epoch: ignored, and the record needs
    /// repair.
    case olderWrap
    /// A leaver's version its final head does not name, until the Rotate decides it.
    case staged
    /// An ended admission's version that is not eligible, kept for the person to decide.
    case held
    /// A content format above this reader's, held unapplied.
    case newer
    /// The version rule applied it.
    case applied
    /// A freeze holds part of it: only its restrictions applied. It dominates and its content
    /// waits, or it would loosen an open conflict, or it is a cleanup.
    case restricted
    /// It conflicts with this Mac's version, or is a branch: its restrictions apply as a
    /// `conflict` reason until a resolution decides.
    case conflict
    /// A cleanup tombstone closed its branch.
    case closedBranch
    /// A branch whose original record this Mac does not hold yet.
    case awaitingOrigin
    /// Another credential here holds its name; its restrictions applied, and name ownership
    /// decides the rest.
    case nameTaken
    /// A group version, which the group rules apply.
    case deferred
}

/// The chain view an apply runs against, and whether the Mac is frozen.
package struct SyncApplyContext: Sendable {
    package let eligibility: SyncEligibility
    package let frozen: Bool

    package init(eligibility: SyncEligibility, frozen: Bool = false) {
        self.eligibility = eligibility
        self.frozen = frozen
    }
}

/// An arrival that verified, with its validated content and, for a credential version, the
/// row it applies as.
struct SyncPreparedArrival {
    let item: SyncInboundItem
    let verdict: SyncEligibility.Verdict
    let content: SyncItemContent
    let record: CredentialRecord?
}

struct SyncApplyEnvironment {
    let eligibility: SyncEligibility
    /// Use Allow from other Macs, as read before the transaction: only a value that reads on.
    let allowRemote: Bool
    let frozen: Bool
    let now: Date
}

struct SyncApplyStep {
    let outcome: SyncApplyOutcome
    /// Credentials whose row the arrival changed, which the caller revalidates.
    let changed: Set<String>
}

extension VaultStore {
    /// Classifies and applies one verified arrival in the caller's transaction.
    func applySyncArrival(_ db: Database, _ arrival: SyncPreparedArrival,
                          environment: SyncApplyEnvironment) throws -> SyncApplyStep {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        var transaction = SyncApplyTransaction(store: self, db: db, tables: tables, environment: environment,
                                               arrival: arrival)
        let outcome = try transaction.run()
        return SyncApplyStep(outcome: outcome, changed: try transaction.finish())
    }
}

/// One arrival's transaction. Every path that changes a credential row first `touch`es it,
/// so `finish` can record what changed in `sync_events` and report the row for revalidation.
struct SyncApplyTransaction {
    let store: VaultStore
    let db: Database
    let tables: SyncTables
    let environment: SyncApplyEnvironment
    let arrival: SyncPreparedArrival
    private var touched: [String] = []
    private var before: [String: CredentialRecord] = [:]
    private var flags: [String: SyncEvent.Changes] = [:]

    init(store: VaultStore, db: Database, tables: SyncTables, environment: SyncApplyEnvironment,
         arrival: SyncPreparedArrival) {
        self.store = store
        self.db = db
        self.tables = tables
        self.environment = environment
        self.arrival = arrival
    }

    var item: SyncInboundItem { arrival.item }
    var version: SyncItemVersion { arrival.item.version }

    /// Step 4.3 and 4.4: a cleanup tombstone against its own branch record, then an arrival
    /// with the applied version's digest to the wrapping rule, both before the covered check;
    /// then covered, staged, held, newer, and only eligible versions go on to the vectors.
    mutating func run() throws -> SyncApplyOutcome {
        if case .setAside = arrival.verdict { return .setAside }
        let record = try tables.itemRecord(version.itemID)
        // An item ID names one record of one kind.
        if let record, record.kind != version.kind { return .setAside }
        if version.meaning == .cleanup { return try cleanup(record) }
        if let record, try record.payload.applied?.version().digest == version.digest { return try wrapping(record) }
        if version.kind == .branch, record?.payload.closed == true { return .ignored }
        let origin = try version.originID.flatMap { try tables.itemRecord($0) }
        if let origin, origin.kind != .credential { return .setAside }
        if try isCovered(by: version.kind == .branch ? origin : record) { return .ignored }
        if version.kind == .branch, let current = try record?.payload.applied?.version(),
           version.vector.compare(current.vector) == .dominated { return .ignored }
        if let held = try alreadyHeld() { return held }
        switch arrival.verdict {
        case .setAside: return .setAside
        case .staged: return .staged
        case .held: return try hold(.endedAdmission, on: version.kind == .branch ? origin : record)
        case .eligible: break
        }
        if arrival.content == .newer { return try hold(.newerFormat, on: nil) }
        switch version.kind {
        case .group: return .deferred
        case .branch: return try branch(record, origin: origin)
        case .credential:
            guard let record, let newest = try record.payload.applied?.version() else { return try dominate(record) }
            switch SyncVersionVector.arrival(version.vector, digest: version.digest, against: newest.vector,
                                             digest: newest.digest) {
            case .ignore: return .ignored
            case .apply: return try dominate(record)
            case .conflict: return try conflict(record)
            }
        }
    }

    /// The wrapping rule: the applied version's digest under a newer wrap epoch only refreshes
    /// the wrap epoch and system fields; under the same one it is ignored; under an older one
    /// it is ignored and the record needs repair.
    mutating func wrapping(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        guard var applied = record.payload.applied, item.wrapEpoch >= applied.wrapEpoch else { return .olderWrap }
        guard item.wrapEpoch > applied.wrapEpoch else { return .ignored }
        applied.wrapEpoch = item.wrapEpoch
        applied.systemFields = item.systemFields
        var record = record
        record.payload.applied = applied
        try tables.save(record)
        return .wrapRefreshed
    }

    /// Dominated by this Mac's newest eligible version of the record, or equal to it with the
    /// same digest: ignored whatever its writer, so never held.
    private func isCovered(by record: SyncItemRecord?) throws -> Bool {
        guard let newest = try newestEligible(record) else { return false }
        switch version.vector.compare(newest.vector) {
        case .dominated: return true
        case .equal: return newest.digest == version.digest
        case .dominates, .concurrent: return false
        }
    }

    /// The applied version if it is eligible, else the fallback if that is.
    private func newestEligible(_ record: SyncItemRecord?) throws -> SyncItemVersion? {
        for stored in [record?.payload.applied, record?.payload.fallback].compactMap({ $0 }) {
            let candidate = try stored.version()
            if case .eligible = environment.eligibility.verdict(for: candidate, wrapEpoch: stored.wrapEpoch) {
                return candidate
            }
        }
        return nil
    }

    /// An arrival already in `sync_held` is held once: decided, it is ignored; otherwise it
    /// stays as it was held.
    func alreadyHeld() throws -> SyncApplyOutcome? {
        guard let held = try tables.heldArrival(itemID: version.itemID, digest: version.digest) else { return nil }
        if held.arrival.decided { return .ignored }
        return held.reason == .newerFormat ? .newer : .held
    }

    /// Keeps the arrival in `sync_held`. A version from an ended admission also opens an
    /// undecided hold, without a cap, on the credential it would change: the record's own,
    /// or for a branch its origin's.
    mutating func hold(_ reason: SyncHeldReason, on target: SyncItemRecord?) throws -> SyncApplyOutcome {
        try tables.hold(item, reason: reason)
        if reason == .endedAdmission, let id = target?.credentialID {
            let digest = version.digest.rawValue
            try updatePermission(id) { $0.openHold(source: digest) }
        }
        return reason == .newerFormat ? .newer : .held
    }

    // MARK: Rows

    /// Notes the credential's row before the arrival first changes it, and what kind of change
    /// the event will record beyond what the rows show.
    mutating func touch(_ id: String, _ change: SyncEvent.Changes = []) throws {
        if !touched.contains(id) {
            touched.append(id)
            before[id] = try currentRow(id)
        }
        flags[id, default: []].formUnion(change)
    }

    func currentRow(_ id: String) throws -> CredentialRecord? {
        try CredentialRecord.fetchOne(db, key: id).map(store.authenticatedCredential)
    }

    /// Changes the permission state of a bound credential and stores its effective permission.
    /// A mapping whose credential is gone changes nothing.
    mutating func updatePermission(_ id: String, _ change: (inout SyncPermissionState) throws -> Void) throws {
        try touch(id)
        _ = try store.updateSyncPermission(db, credentialID: id, change)
    }

    /// Appends an event for each touched credential that changed or that the arrival marked,
    /// and returns the credentials whose row changed.
    mutating func finish() throws -> Set<String> {
        var changed = Set<String>()
        for id in touched {
            guard let after = try currentRow(id) else { continue }
            let previous = before[id]
            let rowChanged = previous.map { CredentialRowTag($0) } != CredentialRowTag(after)
            if rowChanged { changed.insert(id) }
            let changes = SyncEvent.changes(before: previous, after: after).union(flags[id] ?? [])
            guard rowChanged || !(flags[id] ?? []).isEmpty, !changes.isEmpty else { continue }
            try tables.appendEvent(SyncEvent(appliedAt: environment.now, version: version, credentialID: id,
                                             changes: changes))
        }
        return changed
    }
}
