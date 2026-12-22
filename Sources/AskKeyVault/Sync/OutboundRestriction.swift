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
        if try !openBranches(of: record).isEmpty { return true }
        return try !collisions(on: record.itemID).isEmpty || !undecidedHolds(on: record.itemID).isEmpty
    }

    /// What a decision's covering version waits for: a conflict on the original, a collision, or another
    /// undecided hold of the item itself. Open branches, and holds of branches, are decided on their own and do
    /// not stop it (Astra R2-2).
    func blocksCovering(_ record: SyncItemRecord) throws -> Bool {
        if !(record.payload.conflicts ?? []).isEmpty { return true }
        return try !collisions(on: record.itemID).isEmpty || !undecidedHeld(on: record.itemID).isEmpty
    }

    /// What a resolution waits for: a hold, a collision or a conflict on the original. Other open branches do not
    /// stop it; the resolution leaves them open.
    func blocksResolution(_ record: SyncItemRecord) throws -> Bool {
        if !(record.payload.conflicts ?? []).isEmpty { return true }
        if let state = record.payload.permission,
           state.reasons.contains(where: { $0.kind == .withdrawn || $0.kind == .collision }) {
            return true
        }
        // The item's own holds; a held branch is decided by its own resolution, serialized behind this one.
        return try !collisions(on: record.itemID).isEmpty || !undecidedHeld(on: record.itemID).isEmpty
    }

    /// Whether an undecided hold stops every build for the item, its intent kept: a version of the
    /// item, or of a branch of it, in a newer content format, held unapplied, for any kind. A group's
    /// hold from an ended admission builds its automatic Discard instead (`HeldBuild.swift`).
    func holdStopsBuilds(_ record: SyncItemRecord) throws -> Bool {
        for row in try rows(.held) {
            guard case .int64(let raw) = row.columns[2].storage, let reason = SyncHeldReason(rawValue: raw),
                  let held = try? PropertyListDecoder().decode(SyncHeldArrival.self, from: row.payload) else {
                throw SyncStorageError.rowRefused(table: SyncTable.held.rawValue)
            }
            guard !held.decided else { continue }
            let version = try held.version.version()
            // A newer content format stops builds whatever its writer's admission (Astra R1-4).
            guard reason == .newerFormat || (reason == .endedAdmission && version.meaning == .newerContent) else {
                continue
            }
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
    /// clears it, so nothing stays queued over a decision. A pending resolution is never restricted: its
    /// original's applied version is no longer this Mac's side (Fable R1-3).
    ///
    /// While only local-only conflicts are open, a Hide is published at once over the other side (the planner's
    /// decision on #462): a restriction-only version of the conflicting version, its content unchanged but
    /// Hidden, on its vector plus a fresh entry. Its confirmation stands in for that conflicting version
    /// (`OutboundConfirm.swift`), and the intent keeps its base, so both choices still work.
    func restriction(_ record: SyncItemRecord, intent: SyncIntent?, hidden: Bool = false,
                     now: Date) throws -> SyncBuildPlan? {
        guard intent?.resolves == nil else { return nil }
        if let other = try localOnlySide(record) {
            guard hidden || record.payload.permission?.hasHideIntent == true,
                  case .credential(var object)? = try? SyncItemContent(other), object.permission != .hidden else {
                return nil
            }
            object.permission = .hidden
            return SyncBuildPlan(itemID: record.itemID, kind: .credential, base: other.vector,
                                 contentFormat: SyncItemVersion.contentFormat, content: try SyncObjectCoding.encode(object),
                                 restrictionOnly: true, clears: nil)
        }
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
        // Only Keep re-signs withdrawn content (credential-sync spec → Holds).
        guard try !isHeldFromEndedAdmission(applied) else { return nil }
        return applied
    }

    /// The other side of the conflicts open on the original when each is local-only: the newest conflicting
    /// version, which CloudKit holds. Nil otherwise.
    func localOnlySide(_ record: SyncItemRecord) throws -> SyncItemVersion? {
        guard let conflicts = record.payload.conflicts, let last = conflicts.last,
              let reasons = record.payload.permission?.reasons else { return nil }
        for stored in conflicts {
            let source = try stored.version().digest.rawValue
            guard reasons.contains(where: { $0.names(.conflict, source: source) && $0.isLocalOnly }) else { return nil }
        }
        return try last.version()
    }

    /// An outstanding Hide intent over an applied version that is not Hidden, with no intent of its own.
    func hiddenRepublish(_ record: SyncItemRecord, now: Date) throws -> SyncBuildPlan? {
        guard record.kind == .credential, let state = record.payload.permission, state.hasHideIntent else { return nil }
        if try localOnlySide(record) != nil { return try restriction(record, intent: nil, hidden: true, now: now) }
        guard let side = try restrictionSide(record),
              case .credential(let object)? = try? SyncItemContent(side),
              state.needsHiddenPublished(over: object.permission) else { return nil }
        return try restriction(record, intent: nil, hidden: true, now: now)
    }

    /// The items whose outstanding Hide intent needs Hidden published over their applied version. One that cannot
    /// be told is a candidate too, and fails alone in its build.
    func hiddenRepublishCandidates(now: Date) throws -> [SyncID] {
        try readableRecords(kind: .credential).filter { record in
            guard record.payload.permission?.hasHideIntent == true else { return false }
            return (try? pendingIntent(record.itemID) == nil && hiddenRepublish(record, now: now) != nil) ?? true
        }.map(\.itemID)
    }
}
