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
        // A newer format of the item whose row does not open is no less newer.
        let scanned = try scannedRows(.held, where: ["item_id": record.itemID.rawValue,
                                                     "reason": SyncHeldReason.newerFormat.rawValue])
        if scanned.contains(where: { $0.opened == nil }) { return true }
        for row in try heldRows() where !row.arrival.decided {
            let version = try row.version
            // A newer content format stops builds whatever its writer's admission (Astra R1-4).
            guard row.reason == .newerFormat || (row.reason == .endedAdmission && version.meaning == .newerContent) else {
                continue
            }
            if version.itemID == record.itemID || version.originID == record.itemID { return true }
        }
        return false
    }

    /// Which restriction `buildPlan` asks for.
    enum RestrictionRule {
        /// Content goes nowhere from a frozen Mac, so only a confirmed version is restricted, and nothing is loosened.
        case frozen
        /// The content waits for a decision, or does not fit. Nothing is loosened.
        case undecided
        /// The content is in an asset, which may take long to upload, so what restricts goes before it.
        case beforeContent
    }

    enum Restriction {
        /// Nothing to restrict, or nothing to restrict it with.
        case none
        /// A version that says just that awaits confirmation already.
        case awaitsConfirmation
        case build(SyncBuildPlan)
    }

    /// A restriction-only version: this Mac's side with only its permission made stricter, a recycle added
    /// or its expiry shortened, to what the change (or an outstanding Hide) asks for. This Mac's side is its
    /// applied credential version, or, while a conflict on the original is open, the branch it built for its
    /// side (credential-sync spec → Explicit Hide: "a restriction-only version of this Mac's side, its branch
    /// or the original"). None when nothing tightens, or a conflict is open on the original with no branch of
    /// this Mac's: CloudKit holds the other side there, which a version built on the applied one could never
    /// replace. A version that carries all a restriction-only intent asks clears it, so nothing stays queued
    /// over a decision. A resolution that was never built is not restricted by a frozen Mac: its original's
    /// applied version is no longer this Mac's side (Fable R1-3).
    ///
    /// A version awaiting confirmation counts as what the other Macs may have (credential-sync spec → Sending →
    /// Unconfirmed versions): a restriction is due over it too, even one that says what the applied version says,
    /// and what that version carries goes back into the intent. It is due only for what the change or the Hide asks
    /// for, and then loosens nothing in any respect that the version awaiting confirmation restricted. Where this
    /// Mac's side has no confirmed version, its content is the unconfirmed one's, which a frozen Mac never sends.
    ///
    /// While only local-only conflicts are open, a Hide is published at once over the other side (the planner's
    /// decision on #462): a restriction-only version of the conflicting version, its content unchanged but
    /// Hidden, on its vector plus a fresh entry. Its confirmation stands in for that conflicting version
    /// (`OutboundConfirm.swift`), and the intent keeps its base, so both choices still work.
    func restriction(_ record: SyncItemRecord, change: SyncIntent?, hidden: Bool = false, rule: RestrictionRule,
                     now: Date) throws -> Restriction {
        if let other = try localOnlySide(record) { return try localOnlyHide(record, over: other, change: change, hidden: hidden) }
        guard let side = try restrictionSide(record), side.isConfirmed || rule == .undecided,
              case .credential(var object)? = try? SyncItemContent(side.source) else { return .none }
        // What goes before a decision has the content from before. Where CloudKit holds a side that this Mac never applied, it
        // would replace that one, so the restriction goes with the decision itself. An automatic resolution is one too, and
        // names no pair, but it was built on that side. A plain change was not: over that one a restriction is always due. So it
        // is over a restriction that awaits confirmation, which has the content from before already.
        let isDecision = try change?.resolves != nil || change.map(isCoveringIntent) ?? false || !side.coversBase
        if isDecision, !side.coversServer, side.awaited?.restrictionOnly != true { return .none }
        if rule == .beforeContent {
            // One in an asset itself would take as long.
            guard !SyncWriterCap.usesAsset(innerCount: side.source.bytes.count) else { return .none }
        } else if change?.resolves != nil, side.awaited == nil {
            return .none
        }
        let hides = hidden || record.payload.permission?.hasHideIntent == true, deletes = change?.action == .delete
        let recycledAt = try deletes ? now : Self.recycleTime(change?.recycledAt)
        let expiresAt: Date? = try change == nil || deletes ? nil : ownCredentialObject(record)?.expiresAt
        let asked = SyncVersionLimits(permission: hides ? .hidden : change?.permission ?? .allowed, isRecycled: recycledAt != nil,
                                      expiresAt: expiresAt)
        let said = try side.awaited.flatMap { try SyncVersionLimits($0.version()) }
        let others = try [SyncVersionLimits(object)] + (side.awaited?.unconfirmed().compactMap(\.limits) ?? [])
        // The applied version may be stricter than an unconfirmed one that loosened it, which nobody asks to take back.
        guard others.contains(where: asked.isStricter) else { return .none }
        object.tighten(to: asked, recycledAt: recycledAt ?? now)
        if rule != .beforeContent, let awaited = side.awaited {
            // Only what goes before new content takes back a restriction of this Mac's that CloudKit may have.
            let last = awaited.restrictionOnly || awaited.handedOver == true ? [said] : (awaited.replaced ?? []).map(\.limits)
            for case let limits? in last where limits != .deletion { object.tighten(to: limits, recycledAt: recycledAt ?? now) }
        }
        var vector = side.source.vector
        if let awaited = side.awaited {
            if awaited.restrictionOnly || !side.isConfirmed, SyncVersionLimits(object) == said { return .awaitsConfirmation }
            vector = try vector.merged(with: awaited.version().vector)
        }
        // What follows it is built on this vector or above it, a decision's base included.
        if rule == .beforeContent, let base = try change?.base?.vector() { vector = try vector.merged(with: base) }
        let carriesAll = Self.carriesAll(of: change, object)
        return .build(SyncBuildPlan(
            itemID: side.source.itemID, kind: side.source.kind, base: vector, contentFormat: SyncItemVersion.contentFormat,
            content: try SyncObjectCoding.encode(object), restrictionOnly: side.isConfirmed,
            clears: carriesAll ? try pendingIntent(record.itemID)?.sequence : nil, originID: side.source.originID,
            decision: side.isConfirmed ? nil : side.awaited?.decision, choosesPermission: hidden || change?.choosesPermission == true,
            keeps: side.isConfirmed && side.source.itemID == record.itemID && side.awaited != nil && !carriesAll ? change : nil))
    }

    /// The Hide of a local-only conflict's other side, unless one that covers it awaits confirmation already.
    private func localOnlyHide(_ record: SyncItemRecord, over other: SyncItemVersion, change: SyncIntent?, hidden: Bool) throws -> Restriction {
        guard hidden || record.payload.permission?.hasHideIntent == true, case .credential(var object)? = try? SyncItemContent(other),
              object.permission != .hidden else { return .none }
        object.permission = .hidden
        var vector = other.vector
        let awaited = try awaitedVersion(record)
        if let awaited, case let version = try awaited.version() {
            if awaited.restrictionOnly, version.vector.compare(other.vector) == .dominates { return .awaitsConfirmation }
            vector = try vector.merged(with: version.vector)
        }
        return .build(SyncBuildPlan(
            itemID: record.itemID, kind: .credential, base: vector, contentFormat: SyncItemVersion.contentFormat,
            content: try SyncObjectCoding.encode(object), restrictionOnly: true, clears: nil,
            choosesPermission: hidden || change?.choosesPermission == true,
            // The intent keeps its base over an earlier Hide, which is of the other side.
            keeps: awaited?.restrictionOnly == false ? change : nil))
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

    /// What a restriction of this Mac's side builds on.
    private struct RestrictionSide {
        /// The version whose content it carries.
        let source: SyncItemVersion
        /// The version of the same record that awaits confirmation, which it replaces.
        let awaited: SyncBuiltVersion?
        /// `source` is the applied version, which CloudKit has confirmed.
        let isConfirmed: Bool
        /// `source` has taken in what `awaited` was built on, if anything.
        let coversBase: Bool
        /// `source` is the version that CloudKit held last under the record's name, if any, or a later one.
        let coversServer: Bool
    }

    /// The branch this Mac built for its side of a conflict on the original; else the original itself while no conflict is
    /// open on it. Either by its applied version, or by the one awaiting confirmation if it has no other.
    private func restrictionSide(_ record: SyncItemRecord) throws -> RestrictionSide? {
        func side(_ record: SyncItemRecord) throws -> RestrictionSide? {
            let applied = try record.payload.applied?.version(), awaited = try awaitedVersion(record)
            guard let source = try applied ?? awaited?.version() else { return nil }
            return RestrictionSide(source: source, awaited: awaited, isConfirmed: applied != nil,
                                   coversBase: try awaited?.baseVector().map(source.vector.covers) ?? true,
                                   coversServer: try record.payload.server.map { source.vector.covers(try $0.version.vector()) } ?? true)
        }
        if let raw = record.payload.ownBranch, let id = SyncID(rawValue: raw), case let branch = try itemRecord(id),
           branch?.payload.closed != true {
            return try branch.flatMap(side)
        }
        guard (record.payload.conflicts ?? []).isEmpty, record.kind == .credential, let original = try side(record),
              // Only Keep re-signs withdrawn content (credential-sync spec → Holds).
              try !isHeldFromEndedAdmission(original.source) else { return nil }
        return original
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
        guard case .build(let plan) = try restriction(record, change: nil, hidden: true, rule: .frozen, now: now) else { return nil }
        return plan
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

private extension BackupSnapshot.Credential {
    /// Takes over what `limits` says that is stricter.
    mutating func tighten(to limits: SyncVersionLimits, recycledAt: Date) {
        if limits.permission.strictness > permission.strictness { permission = limits.permission }
        if limits.isRecycled, deletedAt == nil { deletedAt = recycledAt }
        if let expiry = limits.expiresAt, expiresAt.map({ expiry < $0 }) ?? true { expiresAt = expiry }
    }
}
