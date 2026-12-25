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
///
/// An original keeps one plan per decided branch, so deciding a second branch loses no obligation of the first.
/// The cleanup needs positive evidence (Astra R1-4, R2-2): the original's applied version, which CloudKit holds,
/// covers both sides the plan decided, whether it is the resolution itself or a later version built on it, even
/// one that a conflict turned the resolution into. A restriction that went before the resolution covers them too, and
/// does not count (`isConfirmed`).
package struct SyncResolutionPlan: Codable, Equatable, Sendable {
    package let originID: Data
    /// The branch the cleanup tombstone closes; nil when no branch carried either side.
    package let branchID: Data?
    /// The resolution's two digests, in ascending byte order.
    package let resolves: [Data]
    /// The new item Keep Both or Keep the Edit saves before the resolution.
    package let newItemID: Data?
    /// The pointwise maximum of both sides, which the resolution's vector raises by a fresh entry. A plan stored
    /// before this field reads as having none and never builds its cleanup.
    package let base: SyncVersionReference?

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

    func digests() throws -> [SyncDigest] {
        try resolves.map {
            guard let digest = SyncDigest(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return digest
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

    /// The original's plans, in queue order.
    func resolutionPlans(_ origin: SyncID) throws -> [SyncQueued<SyncResolutionPlan>] {
        try outbound(origin).compactMap { row in row.value.plan.map { SyncQueued(sequence: row.sequence, value: $0) } }
    }

    /// Queues the plan, replacing an earlier one that decided the same branch or names the same digests.
    func saveResolutionPlan(_ plan: SyncResolutionPlan) throws {
        let origin = try plan.origin
        for existing in try resolutionPlans(origin) where existing.value.resolves == plan.resolves
            || (plan.branchID != nil && existing.value.branchID == plan.branchID) {
            try deleteOutbound(sequence: existing.sequence)
        }
        try saveOutbound(SyncOutboundPayload(plan: plan), origin)
    }

    /// Whether the original's resolution waits for its plan's new item to be confirmed. A new item whose create a
    /// deletion cancelled is gone, and no longer holds the resolution back.
    func waitsForNewItem(_ record: SyncItemRecord, intent: SyncIntent) throws -> Bool {
        guard let resolves = intent.resolves else { return false }
        for plan in try resolutionPlans(record.itemID) where plan.value.resolves == resolves {
            if try !newItemConfirmed(plan.value) { return true }
        }
        return false
    }

    /// The first cleanup tombstone due among the original's plans: the original's applied version covers both
    /// sides the plan decided, its new item is confirmed, and the branch's own version is not awaiting
    /// confirmation. Its vector is the pointwise maximum of the branch version and the original's, plus a fresh
    /// entry; building it ends the plan.
    func cleanupPlan(_ record: SyncItemRecord) throws -> SyncBuildPlan? {
        for queued in try resolutionPlans(record.itemID) {
            let plan = queued.value
            guard let branchID = try plan.id(plan.branchID), try isConfirmed(plan, on: record),
                  try newItemConfirmed(plan), let branch = try itemRecord(branchID), try builtVersion(branchID) == nil,
                  let current = try branch.payload.applied?.version(), current.meaning != .cleanup,
                  let original = try record.payload.applied?.version() else { continue }
            return SyncBuildPlan(itemID: branchID, kind: .branch, base: try current.vector.merged(with: original.vector),
                                 contentFormat: SyncItemVersion.tombstoneFormat, content: Data(), restrictionOnly: false,
                                 clears: queued.sequence, originID: record.itemID, resolves: try plan.digests())
        }
        return nil
    }

    /// Whether the plan has a cleanup to build, now or once CloudKit has confirmed what goes before it. One whose branch
    /// was never confirmed, or that another Mac has closed, owes none.
    func owesCleanup(_ plan: SyncResolutionPlan) throws -> Bool {
        guard plan.base != nil, let branchID = try plan.id(plan.branchID), try itemRecord(plan.origin) != nil,
              let current = try itemRecord(branchID)?.payload.applied?.version() else { return false }
        return current.meaning != .cleanup
    }

    /// Whether CloudKit holds what the plan decided: the original's applied version covers both sides, and is the
    /// resolution, or nothing is on its way that may still carry the decision. The vector alone does not say so: a
    /// restriction that goes before a resolution covers both sides as well, with the content from before.
    private func isConfirmed(_ plan: SyncResolutionPlan, on record: SyncItemRecord) throws -> Bool {
        guard let base = try plan.base?.vector(), let applied = try record.payload.applied?.version(),
              applied.vector.covers(base) else { return false }
        return try applied.resolves.map(\.rawValue) == plan.resolves || !hasUnconfirmedDecision(record)
    }

    /// Whether something that CloudKit has not confirmed may carry a decision about the original: a resolution, whichever
    /// pair it names, because a later one replaces the first and takes its decision along; any other version with content,
    /// because an automatic resolution names no pair, and neither does the version that a Keep publishes in place of a
    /// resolution, also while it is still to be built; or this Mac's branch, if a conflict turned the resolution into it.
    /// None of them waits for a cleanup.
    private func hasUnconfirmedDecision(_ record: SyncItemRecord) throws -> Bool {
        if let waiting = try pendingIntent(record.itemID)?.value,
           waiting.resolves != nil || waiting.revision != nil || waiting.action == .delete { return true }
        if try awaitedVersion(record)?.restrictionOnly == false { return true }
        guard let own = record.payload.ownBranch.flatMap(SyncID.init(rawValue:)), let branch = try itemRecord(own),
              branch.payload.closed != true, branch.payload.applied == nil else { return false }
        return try builtVersion(own) != nil
    }

    /// The sources of the decisions other branches of `original` carry, each decided on the original by its own
    /// resolution: an open branch's `conflict` reason, named by its item ID (a kept branch still queued included),
    /// and a held branch's or held cleanup's undecided hold, named by its digest.
    func branchDecisionSources(of original: SyncItemRecord) throws -> Set<Data> {
        var sources = Set(try branchRecords(origin: original.itemID).map(\.itemID.rawValue))
        for queued in try heldPlans() where queued.value.originID == original.itemID.rawValue {
            sources.insert(queued.value.branchID)
        }
        for row in try heldRows(reason: .endedAdmission) where !row.arrival.decided {
            let version = try row.version
            if version.kind == .branch, version.originID == original.itemID { sources.insert(version.digest.rawValue) }
        }
        return sources
    }

    private func newItemConfirmed(_ plan: SyncResolutionPlan) throws -> Bool {
        guard let newItem = try plan.id(plan.newItemID), let created = try itemRecord(newItem) else { return true }
        return created.payload.applied != nil
    }
}

extension VaultStore {
    /// Ends the plan when it has nothing left to do: the original is gone, the resolution of a plan without a branch
    /// is built or consumed, or another Mac's cleanup already closed the branch.
    func finishResolutionPlan(_ tables: SyncTables, _ queued: SyncQueued<SyncResolutionPlan>) throws {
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
