import AskKeyDevices
import Foundation
import GRDB

/// Name collisions (credential-sync spec → Receiving, steps 5 to 7; Conflicts → Name
/// collisions; Permissions). This Mac keeps its own credential and holds the arrival in
/// `sync_held`, out of the library and the catalog. When this Mac has the item's credential,
/// the arrival's restrictions apply to it at once: a `collision` reason with the permission the
/// arrival carries, and its recycle and shorter expiry in the row, which stay while the
/// collision is open. A collision closes when a version of its item that dominates it applies
/// or is held in its place, when it applies itself after its name became free, or when any
/// other route takes it; the person's choices are T8a's. A version that a held collision still
/// eligible here dominates is a stale replay and is ignored.
extension SyncApplyTransaction {
    /// Holds the arrival as a collision. An arrival that an open collision of its item already
    /// dominates is stale and ignored; otherwise it replaces each open collision it dominates.
    /// The same collision offered again changes nothing. When one is replaced, the row's recycle
    /// state and expiry are computed again from the applied version and every decision still
    /// open, so the replaced one's restrictions leave the row.
    mutating func collide(_ record: SyncItemRecord) throws -> SyncApplyOutcome {
        let open = try tables.collisions(on: version.itemID)
        if try open.contains(where: { try $0.version().vector.compare(version.vector) == .dominates }) { return .ignored }
        let isNew = try !open.contains { try $0.version().digest == version.digest }
        let arriving = version
        let replaced = try closeCollisions(of: arriving.itemID, liftingReasons: false) {
            $0.digest != arriving.digest && arriving.vector.compare($0.vector) == .dominates
        }
        // A stored conflict side offered again, which now applies but meets a held name, is a collision instead: it
        // leaves the conflict, so the same arrival is never both (R4 Astra R2-2).
        var record = record
        let sides = record.payload.conflicts ?? []
        let remaining = try sides.filter { try $0.version().digest != arriving.digest }
        let leftConflict = remaining.count != sides.count
        if leftConflict {
            record.payload.conflicts = remaining.isEmpty ? nil : remaining
            try tables.save(record)
        }
        if isNew { try tables.hold(item, reason: .collision) }
        if let id = record.credentialID, try currentRow(id) != nil, isNew || !replaced.isEmpty || leftConflict {
            try touch(id, .collision)
            let source = version.digest.rawValue, cap = arrival.content.conflictCap
            try updatePermission(id) { state in
                replaced.forEach { state.remove(.collision, source: $0) }
                if leftConflict { state.remove(.conflict, source: source) }
                state.add(.collision(source: source, cap: cap))
            }
            if replaced.isEmpty, !leftConflict { try restrictRow(id) } else { try recomputeLimits(id, original: record) }
        }
        if leftConflict { try reopenHolds(coveredBy: arriving, on: record) }
        return .collision
    }

    /// Opens again the holds the arrival had covered as a conflict side, in the rows and on the credential: an
    /// undecided hold, and `withdrawn` when the held version is the applied one, so its content stays Hidden until
    /// the person decides it (`SyncTables.reopenHolds`).
    private mutating func reopenHolds(coveredBy side: SyncItemVersion, on record: SyncItemRecord) throws {
        let reopened = try tables.reopenHolds(coveredBy: side, on: record, eligibility: environment.eligibility)
        guard !reopened.isEmpty, let id = record.credentialID else { return }
        let applied = try record.payload.applied?.version().digest
        try updatePermission(id) { state in
            for held in reopened {
                state.openHold(source: held.digest.rawValue)
                if held.digest == applied { state.add(.withdrawn(source: held.digest.rawValue)) }
            }
        }
    }

    /// Whether this arrival is an open collision here.
    func isOpenCollision() throws -> Bool {
        guard let held = try tables.heldArrival(itemID: version.itemID, digest: version.digest) else { return false }
        return held.reason == .collision && !held.arrival.decided
    }

    /// Whether an open collision of the item that is still eligible dominates this arrival, so it
    /// is ignored before name ownership sees it and never applies under a name that became free
    /// meanwhile. The same digest offered again is no replay.
    func isSupersededByHeldCollision() throws -> Bool {
        guard version.kind == .credential else { return false }
        for stored in try tables.collisions(on: version.itemID) {
            let held = try stored.version()
            guard held.vector.compare(version.vector) == .dominates else { continue }
            if case .eligible = environment.eligibility.verdict(for: held, wrapEpoch: stored.wrapEpoch) { return true }
        }
        return false
    }

    /// Closes the open collisions of `itemID` that `closes` selects: their `sync_held` rows go
    /// and, unless the caller lifts them itself, their `collision` reasons leave the item's
    /// credential. The caller computes the row's limits again. Returns their reason sources.
    @discardableResult
    mutating func closeCollisions(of itemID: SyncID, liftingReasons: Bool = true,
                                  where closes: (SyncItemVersion) throws -> Bool) throws -> [Data] {
        var lifted: [Data] = []
        for stored in try tables.collisions(on: itemID) {
            let held = try stored.version()
            guard try closes(held) else { continue }
            try tables.deleteHeld(itemID: itemID, digest: held.digest)
            lifted.append(held.digest.rawValue)
        }
        guard liftingReasons, !lifted.isEmpty, let id = try tables.itemRecord(itemID)?.credentialID else { return lifted }
        try updatePermission(id) { state in lifted.forEach { state.remove(.collision, source: $0) } }
        return lifted
    }
}

extension SyncTables {
    /// The open collisions held for `itemID`, in key order.
    func collisions(on itemID: SyncID) throws -> [SyncStoredVersion] {
        try heldVersions(where: ["item_id": itemID.rawValue, "reason": SyncHeldReason.collision.rawValue])
    }

    /// Every open collision, as the arrival to offer again after a fetch.
    func collisionArrivals() throws -> [SyncInboundItem] {
        try heldVersions(where: ["reason": SyncHeldReason.collision.rawValue]).map {
            SyncInboundItem(version: try $0.version(), wrapEpoch: $0.wrapEpoch, systemFields: $0.systemFields)
        }
    }

    func deleteHeld(itemID: SyncID, digest: SyncDigest) throws {
        try delete(.held, where: ["item_id": itemID.rawValue, "digest": digest.rawValue])
    }

    private func heldVersions(where filter: [String: DatabaseValueConvertible?]) throws -> [SyncStoredVersion] {
        try rows(.held, where: filter).compactMap { row in
            guard let held = try? PropertyListDecoder().decode(SyncHeldArrival.self, from: row.payload) else {
                throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue)
            }
            return held.decided ? nil : held.version
        }
    }
}

extension Vault {
    /// Step 7: after the fetch, offers every held collision again through the same name
    /// ownership as a fetch, so one whose name became free applies and the others stay held.
    /// Returns an outcome per collision, in key order.
    @discardableResult
    package func retrySyncCollisions(context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        var local = context
        local.isLocalReoffer = true
        return try applySyncItems(try store.readSyncTables { try $0.collisionArrivals() }, context: local)
    }

    /// After a withdrawal: offers again only the collisions whose admission ended and that are not eligible, which
    /// become holds, frozen or not. One that fails stays a collision, and the next retry or replay offers it again.
    func holdEndedSyncCollisions(context: SyncApplyContext) throws {
        let ended = try store.readSyncTables { try $0.collisionArrivals() }.filter {
            context.eligibility.verdict(for: $0.version, wrapEpoch: $0.wrapEpoch) == .held
        }
        guard !ended.isEmpty else { return }
        var local = context
        local.isLocalReoffer = true
        _ = try applySyncItems(ended, context: local)
    }
}
