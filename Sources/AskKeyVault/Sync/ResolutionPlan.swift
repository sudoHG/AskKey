import AskKeyDevices
import Foundation
import GRDB

/// A resolution plan (credential-sync spec → Conflicts → Resolution plans), persisted in `sync_outbound` under
/// the original's record name with fixed item IDs and version digests, so a retry after a crash repeats it
/// exactly. The person's choice is recorded in one transaction: the original's resolution as its intent, whose
/// base is the pointwise maximum of both sides and which names both digests, and for Keep Both or Keep the
/// Edit the new item's create. The plan then orders the rest: the resolution builds once the new item is
/// confirmed, and the branch's cleanup tombstone, naming the same two digests with a vector that dominates the
/// branch version, once CloudKit confirmed every earlier save. T10b sends what is built.
package struct SyncResolutionPlan: Codable, Equatable, Sendable {
    package let originID: Data
    /// The branch the cleanup tombstone closes; nil when no branch carried either side.
    package let branchID: Data?
    /// The resolution's two digests, in ascending byte order.
    package let resolves: [Data]
    /// The new item Keep Both or Keep the Edit saves before the resolution.
    package let newItemID: Data?

    var origin: SyncID {
        get throws {
            guard let id = SyncID(rawValue: originID) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return id
        }
    }

    func id(_ raw: Data?) throws -> SyncID? {
        try raw.map {
            guard let id = SyncID(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return id
        }
    }
}

extension SyncIntent {
    /// The digests a resolution intent names; empty for any other intent.
    func resolutionDigests() throws -> [SyncDigest] {
        try (resolves ?? []).map {
            guard let digest = SyncDigest(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return digest
        }
    }
}

extension SyncTables {
    /// Every plan, in queue order.
    func resolutionPlans() throws -> [SyncQueued<SyncResolutionPlan>] {
        try outboundRows().compactMap { row in row.value.plan.map { SyncQueued(sequence: row.sequence, value: $0) } }
    }

    func resolutionPlan(_ origin: SyncID) throws -> SyncQueued<SyncResolutionPlan>? {
        try outbound(origin).compactMap { row in row.value.plan.map { SyncQueued(sequence: row.sequence, value: $0) } }.first
    }

    /// Queues the plan, replacing an earlier one for the same original.
    func saveResolutionPlan(_ plan: SyncResolutionPlan) throws {
        let origin = try plan.origin
        if let existing = try resolutionPlan(origin) { try deleteOutbound(sequence: existing.sequence) }
        try append(.outbound, [SyncRecordName.item(origin).text], payload: SyncOutboundPayload(plan: plan).encoded())
    }

    /// Whether the original's resolution waits for the plan's new item to be confirmed. A new item whose create
    /// a deletion cancelled is gone, and no longer holds the resolution back.
    func waitsForNewItem(_ record: SyncItemRecord, intent: SyncIntent) throws -> Bool {
        guard intent.resolves != nil, let plan = try resolutionPlan(record.itemID)?.value,
              let newItem = try plan.id(plan.newItemID), let created = try itemRecord(newItem) else { return false }
        return created.payload.applied == nil
    }

    /// The plan's cleanup tombstone, once every earlier save is confirmed: the original's resolution (or a
    /// version that superseded it) and the new item, if any, are confirmed, and the branch's own version is not
    /// awaiting confirmation. Its vector is the pointwise maximum of the branch version and the original's,
    /// plus a fresh entry; building it ends the plan.
    func cleanupPlan(_ record: SyncItemRecord) throws -> SyncBuildPlan? {
        guard let queued = try resolutionPlan(record.itemID), let branchID = try queued.value.id(queued.value.branchID),
              try !resolutionWaits(record, plan: queued.value) else { return nil }
        guard let branch = try itemRecord(branchID), try builtVersion(branchID) == nil,
              let current = try branch.payload.applied?.version(), current.meaning != .cleanup,
              let original = try record.payload.applied?.version() else { return nil }
        let resolves = try queued.value.resolves.map {
            guard let digest = SyncDigest(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return digest
        }
        return SyncBuildPlan(itemID: branchID, kind: .branch, base: try current.vector.merged(with: original.vector),
                             contentFormat: SyncItemVersion.tombstoneFormat, content: Data(), restrictionOnly: false,
                             clears: queued.sequence, originID: record.itemID, resolves: resolves)
    }

    /// Whether the original's resolution, or the new item before it, is still unsent or unconfirmed.
    private func resolutionWaits(_ record: SyncItemRecord, plan: SyncResolutionPlan) throws -> Bool {
        let pending: [Data]? = try pendingIntent(record.itemID)?.value.resolves
        if pending == plan.resolves { return true }
        if try builtVersion(record.itemID) != nil { return true }
        guard let newItem = try plan.id(plan.newItemID), let created = try itemRecord(newItem) else { return false }
        return created.payload.applied == nil
    }
}

extension VaultStore {
    /// Ends the plans with nothing left to do: the original is gone, the resolution of a plan without a branch
    /// is built, or another Mac's cleanup already closed the branch.
    func finishResolutionPlans(_ tables: SyncTables) throws {
        for queued in try tables.resolutionPlans() {
            let plan = queued.value
            var done = try tables.itemRecord(try plan.origin) == nil
            if let branchID = try plan.id(plan.branchID) {
                let current: SyncItemVersion? = try tables.itemRecord(branchID)?.payload.applied?.version()
                if current?.meaning == .cleanup { done = true }
            } else {
                let pending: [Data]? = try tables.pendingIntent(try plan.origin)?.value.resolves
                if pending != plan.resolves { done = true }
            }
            if done { try tables.deleteOutbound(sequence: queued.sequence) }
        }
    }
}
