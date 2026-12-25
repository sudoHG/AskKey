import AskKeyDevices
import Foundation
import GRDB

/// What applying one arrival did (credential-sync spec → Receiving, steps 4 to 6). The
/// receiver keeps `staged`, `restricted` and `awaitingOrigin` arrivals staged and offers them
/// again, and a `failed` one too, which is not processed; every other outcome has processed the
/// record. A `collision` waits in `sync_held`, and `retrySyncCollisions` offers it again after the
/// fetch.
package enum SyncApplyOutcome: Equatable, Sendable {
    /// It did not verify, or its content failed validation: set it aside.
    case setAside
    /// Covered, dominated, already decided, or the applied version's digest under the same
    /// wrap epoch.
    case ignored
    /// The applied version's digest under a newer wrap epoch, or under the same one with other
    /// system fields: only the wrapping fields changed.
    case wrapRefreshed
    /// The applied version's digest under an older wrap epoch: ignored, and the record needs
    /// repair.
    case olderWrap
    /// A leaver's version its final head does not name, until the Rotate decides it.
    case staged
    /// An eligible version of a credential this Mac deleted for good that dominates what it knows of the
    /// item. The credential stays deleted, whatever arrives: the version only closes what it decides and the
    /// holds it covers. Processed: the receiver drops the staged record, since nothing here would ever end
    /// the wait of a kept one. While frozen it is `restricted` instead, and closes nothing.
    case deletedHere
    /// Applying it threw, or its rename cycle did, and nothing was written. Not processed: the receiver
    /// keeps it staged and offers it again, and the fetch is not applied until another outcome.
    case failed
    /// An ended admission's version that is not eligible, kept for the person to decide.
    case held
    /// A content format above this reader's, held unapplied.
    case newer
    /// The version rule applied it.
    case applied
    /// A freeze holds part of it: only its restrictions applied. It dominates and its content
    /// waits, or it would loosen an open conflict, or it is a cleanup or a group version.
    case restricted
    /// It conflicts with this Mac's version, or is a branch: its restrictions apply as a
    /// `conflict` reason until a resolution decides.
    case conflict
    /// A cleanup tombstone closed its branch.
    case closedBranch
    /// This Mac's own version awaiting confirmation, fetched: CloudKit holds it, so it is the applied
    /// version now.
    case confirmed
    /// A branch whose original record this Mac does not hold yet.
    case awaitingOrigin
    /// Name ownership held it as a collision: another credential here holds its name, or a
    /// lower record name took the name in the same fetch. Its restrictions applied to this
    /// Mac's credential of the item as a `collision` reason.
    case collision
}

/// The authority an apply runs under, the chain view it runs against, whether the Mac is frozen, and this Mac's
/// device ID, which a pending intent counts above every counter for (credential-sync spec → Items → Unsent changes).
package struct SyncApplyContext: Sendable {
    /// Checked around each transaction, inside its exclusive change (`syncStepResult`).
    package let permit: SyncPermit
    package let eligibility: SyncEligibility
    package let frozen: Bool
    /// Nil only before this Mac knows its own admission: an arrival above a pending intent's base
    /// anywhere is then a conflict.
    package let ownDevice: DeviceID?
    /// Arrivals this Mac offers again from its own rows (held collisions, newer formats, a cleanup's re-offer),
    /// not records just fetched: they never clear a record set aside under their name (`HeldCovered.swift`).
    var isLocalReoffer = false

    /// `frozen` has no default, so no caller applies content while a freeze holds by omission (#455 Fable R2-3).
    package init(permit: SyncPermit, eligibility: SyncEligibility, frozen: Bool, ownDevice: DeviceID?) {
        self.permit = permit
        self.eligibility = eligibility
        self.frozen = frozen
        self.ownDevice = ownDevice
    }
}

/// An arrival that verified, with its validated content and, for a credential version, the
/// row it applies as.
struct SyncPreparedArrival {
    let item: SyncInboundItem
    let verdict: SyncEligibility.Verdict
    let content: SyncItemContent
    let record: CredentialRecord?
    /// Name ownership gave its name to a lower record name in the same fetch, or kept it for
    /// a credential that is not freed (`NamesPlan.swift`): it is held as a collision.
    var lostName = false
}

struct SyncApplyEnvironment {
    let eligibility: SyncEligibility
    /// Use Allow from other Macs, as read before the transaction: only a value that reads on.
    let allowRemote: Bool
    let frozen: Bool
    let now: Date
    let ownDevice: DeviceID?
    var isLocalReoffer = false
    /// Whether what changes goes into the log. Not for a merge, which the person has just read and confirmed.
    var recordsEvents = true
}

struct SyncApplyStep {
    let outcomes: [SyncApplyOutcome]
    /// Credentials whose row the arrival changed, which the caller revalidates.
    let changed: Set<String>
    /// Whether the stored group list changed, which changes the catalog.
    let groupsChanged: Bool
    /// Conflicting versions to offer again once this step commits: those of an original whose own branch
    /// a cleanup closed (`ConflictClose.swift`).
    var reoffer: [SyncInboundItem] = []
}

extension VaultStore {
    /// Classifies and applies one verified arrival in the caller's transaction.
    func applySyncArrival(_ db: Database, _ arrival: SyncPreparedArrival,
                          environment: SyncApplyEnvironment) throws -> SyncApplyStep {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        var transaction = SyncApplyTransaction(store: self, db: db, tables: tables, environment: environment,
                                               arrival: arrival)
        let outcome = try transaction.run()
        return SyncApplyStep(outcomes: [outcome], changed: try transaction.finish(),
                             groupsChanged: transaction.groupsChanged, reoffer: transaction.reoffer)
    }
}

/// Where step 4 sends an arrival, before anything is written.
enum SyncApplyRoute {
    case done(SyncApplyOutcome)
    case cleanup(SyncItemRecord?)
    case wrapping(SyncItemRecord)
    case confirm(SyncItemRecord)
    case hold(SyncHeldReason, on: SyncItemRecord?)
    case group(SyncItemRecord?)
    case branch(SyncItemRecord?, origin: SyncItemRecord?)
    case dominate(SyncItemRecord?)
    case deletedHere(SyncItemRecord)
    case conflict(SyncItemRecord)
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
    /// Whether the arrival changed the stored group list.
    var groupsChanged = false
    /// Versions to offer again after the commit (`SyncApplyStep.reoffer`).
    var reoffer: [SyncInboundItem] = []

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
    /// then covered, staged, held, newer, and only eligible versions go on to the vectors. A
    /// held collision offered again goes on too, so name ownership decides it again; a route
    /// that processes it otherwise first closes it, and one that waits keeps it held, as a
    /// freeze does whatever the route, unless its admission ended: a departure makes it a hold,
    /// frozen or not (#477 Neon R1-2).
    mutating func run() throws -> SyncApplyOutcome {
        try refreshHeldWrapping()
        if environment.frozen, arrival.verdict != .held, try isOpenCollision() {
            try keepServerRecord()
            return .collision
        }
        var route = try self.route()
        var closed = false
        switch route {
        case .dominate, .deletedHere, .done(.staged), .done(.setAside): break
        default:
            // Closing rewrites the record, so the arrival is classified again against it, and the
            // row's recycle state and expiry are computed once, after the route, from the row as
            // it was: a collision that becomes a conflict keeps its recycle clock.
            let digest = version.digest
            if try !closeCollisions(of: version.itemID, where: { $0.digest == digest }).isEmpty {
                closed = true
                route = try self.route()
            }
        }
        let local = try localChangeOverWithdrawal(route)
        let outcome: SyncApplyOutcome
        switch route {
        case .done(let done): outcome = done
        case .cleanup(let record): outcome = try cleanup(record)
        case .wrapping(let record): outcome = try wrapping(record)
        case .confirm(let record): outcome = try confirm(record)
        case .hold(let reason, let target): outcome = try hold(reason, on: target)
        case .group(let record): outcome = try group(record)
        case .branch(let record, let origin): outcome = try branch(record, origin: origin)
        case .dominate(let record): outcome = try dominate(record)
        case .deletedHere(let record): outcome = try dropDeletedHere(record)
        case .conflict(let record): outcome = try conflict(record)
        }
        if closed, let record = try tables.itemRecord(version.itemID), let id = record.credentialID {
            try recomputeLimits(id, original: record)
        }
        if outcome == .applied { try tables.retireBuilt(supersededBy: version) }
        if outcome == .applied, let local { try moveLocalChange(local) }
        try settleHolds(after: outcome)
        if outcome != .setAside { try keepServerRecord() }
        return outcome
    }

    /// Keeps the record just fetched, by its system fields and version, on its item's record, whatever
    /// Receiving did with its content; a version offered again from this Mac's own rows may carry older
    /// fields.
    private func keepServerRecord() throws {
        guard !environment.isLocalReoffer, let server = SyncServerRecord(item) else { return }
        guard var record = try tables.itemRecord(version.itemID) else {
            return try tables.noteUnrecorded(version.itemID, under: item.wrapEpoch)
        }
        guard record.payload.server != server else { return }
        record.payload.server = server
        try tables.save(record)
    }

    /// Classifies the arrival against this Mac's rows without writing anything.
    func route() throws -> SyncApplyRoute {
        if case .setAside = arrival.verdict { return .done(.setAside) }
        let record = try tables.itemRecord(version.itemID)
        // An item ID names one record of one kind, and a branch record one original (Fable R1-6).
        if let record, record.kind != version.kind { return .done(.setAside) }
        if version.kind == .branch, let record, let origin = try tables.branchOrigin(record), origin != version.originID {
            return .done(.setAside)
        }
        // This Mac's own version awaiting confirmation, a cleanup tombstone included, fetched back.
        if let record, try tables.builtVersion(record.itemID)?.value.version().digest == version.digest {
            return .confirm(record)
        }
        if version.meaning == .cleanup { return .cleanup(record) }
        if let record, try record.payload.applied?.version().digest == version.digest { return .wrapping(record) }
        if version.kind == .branch, record?.payload.closed == true { return .done(.ignored) }
        let origin = try version.originID.flatMap { try tables.itemRecord($0) }
        if let origin, origin.kind != .credential { return .done(.setAside) }
        if try isCovered(by: version.kind == .branch ? origin : record) { return .done(.ignored) }
        if version.kind == .branch, let record {
            // This Mac's own branch may come back in a version that a later one replaced before CloudKit confirmed it. That is no
            // conflict with this Mac's credential, and nobody could decide it.
            let newer = try [record.payload.applied?.version(), tables.builtVersion(record.itemID)?.value.version()].compactMap { $0 }
            if newer.contains(where: { version.vector.compare($0.vector) == .dominated }) { return .done(.ignored) }
        }
        if try isSupersededByHeldCollision() { return .done(.ignored) }
        if let held = try alreadyHeld() { return .done(held) }
        switch arrival.verdict {
        case .setAside: return .done(.setAside)
        case .staged: return .done(.staged)
        case .held, .eligible: break
        }
        // A newer content format is held unapplied whatever its writer's admission, so neither a departure nor
        // a decision replaces it before a reader understands it (Astra R1-4).
        if arrival.content == .newer { return .hold(.newerFormat, on: nil) }
        if case .held = arrival.verdict {
            let side = version.kind == .branch ? origin : record
            if try isCoveredByConflictSide(side) { return .done(.ignored) }
            return .hold(.endedAdmission, on: side)
        }
        switch version.kind {
        case .group: return .group(record)
        case .branch: return .branch(record, origin: origin)
        case .credential:
            guard let record else { return .dominate(nil) }
            // This Mac's newest version, sent or not: a pending intent is never replaced unseen.
            switch try tables.ownNewest(record).arrival(version, ownDevice: environment.ownDevice) {
            case .ignore: return .done(.ignored)
            case .conflict:
                if try coversWithdrawnPermissionChange(record) { return .dominate(record) }
                return .conflict(record)
            case .apply:
                // A mapping kept after this Mac deleted its credential for good: a dominating version
                // never recreates the row or clears the deletion marker. A tombstone recreates nothing, so
                // it applies.
                if version.contentFormat != SyncItemVersion.tombstoneFormat, let id = record.credentialID,
                   try !CredentialRecord.exists(db, key: id) { return .deletedHere(record) }
                return .dominate(record)
            }
        }
    }

    /// The wrapping rule: the applied version's digest under a newer wrap epoch only refreshes
    /// the wrap epoch and system fields; under the same one only the system fields, when the
    /// record just fetched has others; under an older one it is ignored and the record needs repair.
    mutating func wrapping(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        guard var applied = record.payload.applied, item.wrapEpoch >= applied.wrapEpoch else { return .olderWrap }
        let refreshes: Bool = !environment.isLocalReoffer && item.systemFields != nil
            && item.systemFields != applied.systemFields
        guard item.wrapEpoch > applied.wrapEpoch || refreshes else { return .ignored }
        applied.wrapEpoch = item.wrapEpoch
        applied.systemFields = item.systemFields
        var record = record
        record.payload.applied = applied
        try tables.save(record)
        return .wrapRefreshed
    }

    /// Dominated by this Mac's newest eligible version of the record, or equal to it with the
    /// same digest: ignored whatever its writer, so never held. This Mac's own pending intent and
    /// the version it built count, as its own newest versions.
    private func isCovered(by record: SyncItemRecord?) throws -> Bool {
        if let record {
            let own = try tables.ownNewest(record)
            if case .pending = own, own.arrival(version, ownDevice: environment.ownDevice) == .ignore { return true }
        }
        guard let newest = try newestEligible(record) else { return false }
        switch version.vector.compare(newest.vector) {
        case .dominated: return true
        case .equal: return newest.digest == version.digest
        case .dominates, .concurrent: return false
        }
    }

    /// The version this Mac built if it is eligible, else the applied version if it is, else the
    /// fallback if that is.
    private func newestEligible(_ record: SyncItemRecord?) throws -> SyncItemVersion? {
        if let record, let built = try tables.builtVersion(record.itemID)?.value,
           case .eligible = environment.eligibility.verdict(for: try built.version(), wrapEpoch: built.epoch),
           try tables.ownVersion(record)?.digest == built.version().digest {
            return try built.version()
        }
        for stored in [record?.payload.applied, record?.payload.fallback].compactMap({ $0 }) {
            let candidate = try stored.version()
            if case .eligible = environment.eligibility.verdict(for: candidate, wrapEpoch: stored.wrapEpoch) {
                return candidate
            }
        }
        return nil
    }

    /// An arrival already in `sync_held` is held once: decided, it is ignored; otherwise it
    /// stays as it was held, except that a collision goes on, so name ownership decides it again. One whose row does not
    /// open goes on as a new arrival, which is held again if it was held for a departure, and undecided.
    func alreadyHeld() throws -> SyncApplyOutcome? {
        guard let held = try tables.ifReadable({
            try tables.heldArrival(itemID: version.itemID, digest: version.digest)
        }) ?? nil else { return nil }
        if held.arrival.decided { return .ignored }
        switch held.reason {
        case .collision: return nil
        // Once this reader understands the format, the version goes on as any arrival (#455 Fable R2-2).
        case .newerFormat: return version.meaning == .newerContent ? .newer : nil
        case .endedAdmission: return .held
        }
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
            guard environment.recordsEvents, rowChanged || !(flags[id] ?? []).isEmpty, !changes.isEmpty else { continue }
            try tables.appendEvent(SyncEvent(appliedAt: environment.now, version: version, credentialID: id,
                                             changes: changes))
        }
        return changed
    }
}
