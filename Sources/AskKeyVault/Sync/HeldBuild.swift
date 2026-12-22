import AskKeyDevices
import Foundation
import GRDB

/// What building a hold's version changes beside the version it stores.
enum SyncHeldBuildEffect: Equatable {
    /// The branch a Keep turned this Mac's waiting change into: its original's credential takes the branch's
    /// `conflict` reason, as for a branch that arrived, until a resolution decides.
    case keptBranch(origin: SyncID, cap: CredentialPermission)
    /// A group's automatic Discard: the held versions it covers are decided, the conflicting versions it took in
    /// close, and the group record exists.
    case discardedGroup(digests: [SyncDigest], base: SyncVersionReference, closes: [SyncDigest])
}

/// Builds that holds decide (credential-sync spec → Holds), from stored state alone, ahead of every other build
/// of the item. T10b sends what is built.
///
/// - A group holds no prompt: while it holds an undecided version from an ended admission, its Discard is
///   automatic, built here with a covering vector from this Mac's waiting change if any, else its newest
///   eligible version, else `present` false. The build marks those holds decided in its transaction.
/// - The branch a Keep turned a waiting change into is built once the kept version is built, so it takes the
///   higher counter and stays concurrent with the kept version, which covers the held one.
extension SyncTables {
    func heldBuildPlan(_ record: SyncItemRecord, writer: DeviceID, frozen: Bool) throws -> SyncBuildPlan? {
        // A freeze holds content, and groups confer no authority, so neither builds while it holds.
        guard !frozen else { return nil }
        switch record.kind {
        case .group: return try heldGroupPlan(record)
        case .branch: return try keptBranchPlan(record, writer: writer)
        case .credential: return nil
        }
    }

    /// The items a hold builds for: groups with an undecided hold from an ended admission, and kept branches.
    func heldCandidates() throws -> [SyncID] {
        var candidates: [SyncID] = []
        for row in try heldRows(reason: .endedAdmission) where !row.arrival.decided {
            let version = try row.version
            if version.kind == .group { candidates.append(version.itemID) }
        }
        for queued in try heldPlans() {
            guard let branch = SyncID(rawValue: queued.value.branchID) else {
                throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
            }
            candidates.append(branch)
        }
        return candidates
    }

    /// A group this Mac holds a version of from an ended admission but has no record for yet.
    func heldGroupRecord(_ itemID: SyncID) throws -> SyncItemRecord? {
        let held = try undecidedHeld(on: itemID)
        guard try held.contains(where: { try $0.version.kind == .group }) else { return nil }
        return SyncItemRecord(itemID: itemID, kind: .group)
    }

    private func heldGroupPlan(_ record: SyncItemRecord) throws -> SyncBuildPlan? {
        let held = try undecidedHeld(on: record.itemID).map { try $0.version }
        guard let first = held.first else { return nil }
        var base = try coveringBase(held, record: record)
        let pending = try pendingIntent(record.itemID)
        var content = pending?.value.revision
        if content == nil, let own = try eligibleOwnVersion(record),
           case .group(let name, let present)? = try? SyncItemContent(own) {
            content = try SyncObjectCoding.encodeGroup(name: name, present: present)
        }
        if content == nil, case .group(let name, _)? = try? SyncItemContent(first) {
            content = try SyncObjectCoding.encodeGroup(name: name, present: false)
        }
        guard var content else { return nil }
        // An open conflict on the group is settled by the same version: it takes in each conflicting version and,
        // as the automatic resolution does, keeps the group present if either side has it (Astra R1-11).
        let conflicts = try (record.payload.conflicts ?? []).map { try $0.version() }
        if !conflicts.isEmpty {
            var vector = try base.vector()
            var present = try SyncObjectCoding.group(content).present
            for side in conflicts {
                vector = try vector.merged(with: side.vector)
                if case .group(_, true)? = try? SyncItemContent(side) { present = true }
            }
            base = SyncVersionReference(digest: first.digest, vector: vector)
            content = try SyncObjectCoding.encodeGroup(name: try SyncObjectCoding.group(content).name, present: present)
        }
        return SyncBuildPlan(itemID: record.itemID, kind: .group, base: try base.vector(),
                             contentFormat: SyncItemVersion.contentFormat, content: content, restrictionOnly: false,
                             clears: pending?.sequence,
                             effect: .held(.discardedGroup(digests: held.map(\.digest), base: base,
                                                           closes: conflicts.map(\.digest))))
    }

    private func keptBranchPlan(_ record: SyncItemRecord, writer: DeviceID) throws -> SyncBuildPlan? {
        guard record.payload.closed != true, let queued = try heldPlan(branchID: record.itemID) else { return nil }
        let waiting = queued.value.waiting
        guard let origin = SyncID(rawValue: queued.value.originID), let original = try itemRecord(origin) else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        guard try pendingIntent(origin) == nil else { return nil }
        let base = try waiting.base?.vector()
        if waiting.action == .delete {
            return SyncBuildPlan(itemID: record.itemID, kind: .branch, base: base,
                                 contentFormat: SyncItemVersion.tombstoneFormat, content: Data(), restrictionOnly: false,
                                 clears: queued.sequence, originID: origin,
                                 effect: .held(.keptBranch(origin: origin, cap: .allowed)))
        }
        // Content a reader refuses, or over the writer's cap, stays in the plan, local.
        guard let content = try encodedContent(waiting, record: original), Self.isValidContent(content),
              SyncWriterCap.fits(vectorCount: SyncWriterCap.vectorCount(base: base, writer: writer),
                                 contentCount: content.count) else { return nil }
        let cap = try SyncObjectCoding.storedCredential(content).permission
        return SyncBuildPlan(itemID: record.itemID, kind: .branch, base: base, contentFormat: SyncItemVersion.contentFormat,
                             content: content, restrictionOnly: false, clears: queued.sequence, originID: origin,
                             effect: .held(.keptBranch(origin: origin, cap: cap)))
    }
}

extension SyncTables {
    /// Queues the content of `branch`, a branch of `origin` this Mac published, to publish again under its own item:
    /// its newest version `own`, made explicit, on that version's vector. It is built after the original's versions
    /// built here, with a fresh counter, so it stays concurrent with them; its conflict is not ready until that
    /// version is confirmed here (`SyncRecordPayload.republishing`).
    func queueRepublish(_ branch: inout SyncItemRecord, origin: SyncItemRecord, own: SyncItemVersion) throws {
        var republish = SyncIntent(itemID: origin.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                                   credentialID: origin.credentialID, base: SyncVersionReference(own), action: .delete)
        if case .credential(let object)? = try? SyncItemContent(own) {
            republish.action = .update
            republish.revision = try SyncObjectCoding.encode(object)
            republish.permission = object.permission
            republish.recycledAt = object.deletedAt.map { sharedDateFormatter.string(from: $0) }
        }
        branch.payload.republishing = true
        try save(branch)
        try saveHeldPlan(SyncHeldPlan(originID: origin.itemID.rawValue, branchID: branch.itemID.rawValue, waiting: republish))
    }

    /// After `version` of the original is built here: each open branch of it that this Mac published, kept or
    /// republished, and whose newest version `version` dominates, is queued to publish again. Otherwise a Mac that
    /// takes the original's version first ignores the branch as covered until this Mac resolves it (R5 Astra R1-4
    /// = Fable R1-2). This Mac's own side is not such a branch.
    func republishDominatedBranches(of version: SyncItemVersion) throws {
        guard version.kind == .credential, let origin = try itemRecord(version.itemID) else { return }
        for var branch in try branchRecords(origin: version.itemID) where branch.payload.closed != true
            && branch.payload.withdrawn != true && branch.payload.createdHere != true {
            guard try heldPlan(branchID: branch.itemID) == nil,
                  let own = try newestOwn(branch.itemID, applied: branch.payload.applied),
                  own.writerDevice == version.writerDevice, version.vector.compare(own.vector) == .dominates else { continue }
            try queueRepublish(&branch, origin: origin, own: own)
        }
    }

    /// Saves a branch that closes, with what it would still publish retired in the same transaction: its queued
    /// kept or republish plan, and its republish marker. When another Mac closed it, a version of it built here and
    /// unconfirmed, other than a cleanup, leaves the send queue too (Astra R2-1). When this Mac's own resolution
    /// closes it (`keepingBuilt`), that version is the one the resolution names, and it stays due, so the plan's
    /// cleanup, which waits for it, can follow (fix round 5). A version that retires while the closing one names it
    /// in `resolves` was in CloudKit, unconfirmed here, so a departure that could read it lists its values (#467
    /// Astra R2-2).
    func retirePublications(ofClosed branch: inout SyncItemRecord, by resolves: [SyncDigest] = [],
                            keepingBuilt: Bool = false) throws {
        branch.payload.republishing = nil
        let plan = try heldPlan(branchID: branch.itemID)
        let built = try builtVersion(branch.itemID)
        // With no applied version, what retires may be all that names the original: the record keeps it (R6 Astra R2-1).
        if branch.payload.applied == nil, branch.payload.origin == nil {
            branch.payload.origin = try built?.value.version().originID?.rawValue ?? plan?.value.originID
        }
        try save(branch)
        if let plan { try deleteOutbound(sequence: plan.sequence) }
        if !keepingBuilt, let built, case let version = try built.value.version(), version.meaning != .cleanup {
            if resolves.contains(version.digest) { try recordConfirmedExposureValues(of: version) }
            try deleteOutbound(sequence: built.sequence)
        }
    }
}

extension VaultStore {
    /// A hold build's effect, in its transaction; returns the credentials whose row changed.
    func applyHeldBuildEffect(_ tables: SyncTables, _ plan: SyncBuildPlan, _ effect: SyncHeldBuildEffect) throws
        -> [String] {
        switch effect {
        case .keptBranch(let origin, let cap):
            guard try tables.itemRecord(plan.itemID)?.payload.closed != true,
                  let id = try tables.itemRecord(origin)?.credentialID else { return [] }
            let source = plan.itemID.rawValue
            let change = try updateSyncPermission(tables.db, credentialID: id) { $0.add(.conflict(source: source, cap: cap)) }
            return change?.changed == true ? [id] : []
        case .discardedGroup(let digests, let base, let closes):
            if var record = try tables.itemRecord(plan.itemID) {
                if !closes.isEmpty {
                    let open = try (record.payload.conflicts ?? []).filter { try !closes.contains($0.version().digest) }
                    record.payload.conflicts = open.isEmpty ? nil : open
                    try tables.save(record)
                }
            } else {
                try tables.save(SyncItemRecord(itemID: plan.itemID, kind: .group))
            }
            for digest in digests {
                try tables.decideHeld(itemID: plan.itemID, digest: digest, decision: .discard, covering: base)
            }
            return []
        }
    }
}
