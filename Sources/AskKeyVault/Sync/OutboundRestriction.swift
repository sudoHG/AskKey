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

    /// A restriction-only version: this Mac's applied credential version with only its permission made
    /// stricter, a recycle added or its expiry shortened, to what the intent (or an outstanding Hide)
    /// asks for. Nil when the item was never published or nothing tightens. Nil too while a conflict on
    /// the original is open: CloudKit holds the other side there, which a version built on the applied
    /// one could never replace, so the restriction belongs on this Mac's branch (T8a).
    func restriction(_ record: SyncItemRecord, intent: SyncIntent?, hidden: Bool = false,
                     now: Date) throws -> SyncBuildPlan? {
        guard (record.payload.conflicts ?? []).isEmpty, let applied = try record.payload.applied?.version(),
              applied.kind == .credential, case .credential(var object)? = try? SyncItemContent(applied) else {
            return nil
        }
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
        return SyncBuildPlan(itemID: record.itemID, kind: .credential, base: applied.vector,
                             contentFormat: SyncItemVersion.contentFormat, content: try SyncObjectCoding.encode(object),
                             restrictionOnly: true, clears: nil)
    }

    /// An outstanding Hide intent over an applied version that is not Hidden, with no intent of its own.
    func hiddenRepublish(_ record: SyncItemRecord, now: Date) throws -> SyncBuildPlan? {
        guard record.kind == .credential, let state = record.payload.permission, state.hasHideIntent,
              let applied = try record.payload.applied?.version(),
              case .credential(let object)? = try? SyncItemContent(applied),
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
