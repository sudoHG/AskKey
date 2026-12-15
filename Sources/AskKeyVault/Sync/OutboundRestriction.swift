import AskKeyDevices
import Foundation
import GRDB

/// Restriction-only versions and the holds that stop a build (credential-sync spec → Sending →
/// Restriction-only versions; Permissions → Explicit Hide; Items: a newer content format is held
/// unapplied, never overwritten; Holds). A restriction-only version is this Mac's applied version with
/// only its permission made stricter, a recycle added or its expiry shortened; queued content never
/// goes into it.
extension SyncTables {
    /// Whether a hold, a published conflict, a collision or an open branch is decided elsewhere for the
    /// credential item, so its intent builds only a restriction and waits for the decision.
    func hasOpenDecision(_ record: SyncItemRecord) throws -> Bool {
        if record.payload.permission?.hasOpenDecision == true || !(record.payload.conflicts ?? []).isEmpty { return true }
        if try branchRecords(origin: record.itemID).contains(where: { $0.payload.closed != true }) { return true }
        return try !collisions(on: record.itemID).isEmpty || !undecidedHolds(on: record.itemID).isEmpty
    }

    /// Whether an undecided hold stops every build for the item, its intent kept: a version of the
    /// item, or of a branch of it, in a newer content format, held unapplied, for any kind; and for a
    /// group, a version from an ended admission too, whose covering version T8b builds.
    func holdStopsBuilds(_ record: SyncItemRecord) throws -> Bool {
        for row in try rows(.held) {
            guard case .int64(let raw) = row.columns[2].storage, let reason = SyncHeldReason(rawValue: raw),
                  let held = try? PropertyListDecoder().decode(SyncHeldArrival.self, from: row.payload) else {
                throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue)
            }
            guard !held.decided else { continue }
            switch reason {
            case .collision: continue
            case .endedAdmission: guard record.kind == .group else { continue }
            case .newerFormat: break
            }
            let version = try held.version.version()
            if version.itemID == record.itemID || version.originID == record.itemID { return true }
        }
        return false
    }

    /// A restriction-only version: this Mac's side with only its permission made stricter, a recycle added
    /// or its expiry shortened, to what the intent (or an outstanding Hide) asks for. This Mac's side is its
    /// applied credential version, or, while a conflict on the original is open, the branch it built for its
    /// side (credential-sync spec → Explicit Hide: "a restriction-only version of this Mac's side, its branch
    /// or the original"). Nil when the item was never published, nothing tightens, or a conflict is open on
    /// the original with no branch of this Mac's: CloudKit holds the other side there, which a version built
    /// on the applied one could never replace. A version that carries all a restriction-only intent asks
    /// clears it, so nothing stays queued over a decision.
    func restriction(_ record: SyncItemRecord, intent: SyncIntent?, hidden: Bool = false,
                     now: Date) throws -> SyncBuildPlan? {
        guard let side = try restrictionSide(record), case .credential(var object)? = try? SyncItemContent(side) else {
            return nil
        }
        let applied = side
        let original = object
        let permission = hidden ? CredentialPermission.hidden : intent?.permission
        if let permission, permission.strictness > object.permission.strictness { object.permission = permission }
        if object.deletedAt == nil, let intent {
            if intent.action == .delete {
                object.deletedAt = now
            } else if let recycled = try Self.recycleTime(intent.recycledAt) {
                object.deletedAt = recycled
            }
        }
        if let intent, intent.action != .delete, let expiry = try ownCredentialObject(record)?.expiresAt,
           object.expiresAt.map({ expiry < $0 }) ?? true {
            object.expiresAt = expiry
        }
        guard object != original else { return nil }
        let queued = try Self.carriesAll(of: intent, object) ? pendingIntent(record.itemID)?.sequence : nil
        return SyncBuildPlan(itemID: applied.itemID, kind: applied.kind, base: applied.vector,
                             contentFormat: SyncItemVersion.contentFormat, content: try SyncObjectCoding.encode(object),
                             restrictionOnly: true, clears: queued, originID: applied.originID)
    }

    /// Whether a restriction-only version carrying `object` carries all the intent asks: it has no content,
    /// deletion or resolution, and its permission and recycle state are the version's.
    private static func carriesAll(of intent: SyncIntent?, _ object: BackupSnapshot.Credential) -> Bool {
        guard let intent, intent.revision == nil, intent.action != .delete, intent.resolves == nil else { return false }
        if let permission = intent.permission, permission != object.permission { return false }
        let recycled: Bool = intent.recycledAt != nil
        let published: Bool = object.deletedAt != nil
        return recycled == published
    }

    /// The version a restriction of this Mac's side builds on: the branch it built for its side of a conflict
    /// on the original, unless that branch awaits confirmation; else the applied credential version while no
    /// conflict is open on the original.
    private func restrictionSide(_ record: SyncItemRecord) throws -> SyncItemVersion? {
        if let raw = record.payload.ownBranch, let branch = SyncID(rawValue: raw),
           try itemRecord(branch)?.payload.closed != true {
            guard try builtVersion(branch) == nil else { return nil }
            return try itemRecord(branch)?.payload.applied?.version()
        }
        guard (record.payload.conflicts ?? []).isEmpty, let applied = try record.payload.applied?.version(),
              applied.kind == .credential else { return nil }
        return applied
    }

    /// An outstanding Hide intent over an applied version that is not Hidden, with no intent of its own.
    func hiddenRepublish(_ record: SyncItemRecord, now: Date) throws -> SyncBuildPlan? {
        guard record.kind == .credential, let state = record.payload.permission, state.hasHideIntent,
              let side = try restrictionSide(record),
              case .credential(let object)? = try? SyncItemContent(side),
              state.needsHiddenPublished(over: object.permission) else { return nil }
        return try restriction(record, intent: nil, hidden: true, now: now)
    }

    /// The items whose outstanding Hide intent needs Hidden published over their applied version.
    func hiddenRepublishCandidates(now: Date) throws -> [SyncID] {
        try itemRecords(kind: .credential).filter { record in
            guard record.payload.permission?.hasHideIntent == true else { return false }
            return try pendingIntent(record.itemID) == nil && hiddenRepublish(record, now: now) != nil
        }.map(\.itemID)
    }
}
