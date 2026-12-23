import AskKeyDevices
import Foundation
import GRDB

/// What a build changes beside the version it stores.
enum SyncBuildEffect: Equatable {
    case none
    /// A branch for this Mac's side of the conflict open on the original: the branch record is created and the
    /// original names it as this Mac's side; the conflict becomes published, and any version of this Mac's on
    /// the original that the branch carries is retired.
    case branch(origin: SyncID)
    /// An automatic resolution: every conflict it dominates closes, and a credential's base takes the stricter
    /// permission it publishes.
    case automatic(stricter: CredentialPermission?)
    /// A version a hold decides (`HeldBuild.swift`).
    case held(SyncHeldBuildEffect)

    var changesReasons: Bool { self != .none }
    /// It publishes or settles this Mac's side of an open conflict.
    var decidesConflict: Bool {
        switch self {
        case .branch, .automatic: true
        case .none, .held: false
        }
    }
}

/// Conflicts at build time (credential-sync spec → Conflicts; Receiving, step 7: "build branches from the
/// revisions of pending intents found in conflict"). For an item whose original holds a conflicting version
/// and whose own side is unsent, a pending intent or a version built here awaiting confirmation, this Mac
/// saves an automatic resolution when the identity predicate allows, else re-signs its side as a branch: a
/// kind 3 item whose `originID` is the original. A pending intent becomes the branch with a fresh counter on
/// its own base; a built version keeps its vector. Content over the writer's cap or refused by a reader
/// builds no branch: the conflict is local-only, shown here alone, until an edit makes it fit.
extension SyncTables {
    /// The branch or automatic resolution due for the item, or a resolution plan's cleanup tombstone; nil
    /// when none is (no conflict, a branch of this Mac's already open, no unsent side, frozen, or local-only).
    func conflictPlan(_ record: SyncItemRecord, writer: DeviceID, frozen: Bool) throws -> SyncBuildPlan? {
        // A freeze holds content and lifts nothing, so neither a cleanup nor a branch is built while it holds.
        guard !frozen else { return nil }
        if let cleanup = try cleanupPlan(record) { return cleanup }
        // Keep Both's order holds before a conflict can consume the resolution (Astra R2-2).
        if let intent = try pendingIntent(record.itemID)?.value, try waitsForNewItem(record, intent: intent) { return nil }
        guard record.kind != .branch, let conflicts = record.payload.conflicts, !conflicts.isEmpty,
              try !hasOpenOwnBranch(record), let side = try ownUnsentSide(record) else { return nil }
        // This Mac's side waits on an undecided hold of the item itself, whose decision comes first; a held branch
        // waits for this conflict instead (Astra R2-2).
        guard try undecidedHeld(on: record.itemID).isEmpty else { return nil }
        let others = try conflicts.map { try $0.version() }
        // A side that covers the withdrawn version this Mac's unsent change was made over is due to apply, and the
        // change moves onto it (`coveringMoves`): no branch re-signs the withdrawn content first (#466 Fable R1-2).
        if let base = try withdrawnPermissionChange(record)?.intent.base?.vector(),
           others.contains(where: { $0.vector.compare(base) == .dominates }) { return nil }
        var merged = side.base
        for other in others { merged = try merged?.merged(with: other.vector) ?? other.vector }
        if let resolution = try automatic(record, side: side, others: others) {
            var resolves: [SyncDigest] = []
            if let own = side.digest, others.count == 1 { resolves = [own, others[0].digest] }
            return SyncBuildPlan(itemID: record.itemID, kind: record.kind, base: merged,
                                 contentFormat: resolution.content == nil ? SyncItemVersion.tombstoneFormat
                                     : SyncItemVersion.contentFormat,
                                 content: resolution.content ?? Data(), restrictionOnly: false, clears: side.intent,
                                 resolves: resolves, effect: .automatic(stricter: resolution.stricter),
                                 // A decision's content stays the decision's (R4 Astra R1-5).
                                 decision: side.decision)
        }
        guard record.kind == .credential, let content = try branchContent(side, writer: writer) else { return nil }
        return SyncBuildPlan(itemID: .random(), kind: .branch, base: side.base,
                             contentFormat: content.isEmpty ? SyncItemVersion.tombstoneFormat : SyncItemVersion.contentFormat,
                             content: content, restrictionOnly: false, clears: side.intent ?? side.built,
                             originID: record.itemID, vector: side.intent == nil ? side.base : nil,
                             effect: .branch(origin: record.itemID))
    }

    /// The originals whose conflict a version built here meets with no pending intent, and the originals
    /// of resolution plans, which build their cleanup tombstones.
    func conflictCandidates() throws -> [SyncID] {
        var candidates: [SyncID] = []
        for record in try readableRecords(kind: .credential) + readableRecords(kind: .group) {
            guard let conflicts = record.payload.conflicts, !conflicts.isEmpty else { continue }
            // An outbound row that does not open fails its item alone, in its build.
            if (try? builtVersion(record.itemID) != nil) ?? true { candidates.append(record.itemID) }
        }
        for plan in try resolutionPlans() { candidates.append(try plan.value.origin) }
        return candidates
    }

    /// The originals with an open conflict.
    func itemsInConflict() throws -> [SyncID] {
        try (readableRecords(kind: .credential) + readableRecords(kind: .group))
            .filter { !($0.payload.conflicts ?? []).isEmpty }.map(\.itemID)
    }

    /// Whether this Mac's side of the conflict on the original lives on an open branch it built.
    func hasOpenOwnBranch(_ record: SyncItemRecord) throws -> Bool {
        guard let raw = record.payload.ownBranch, let branch = SyncID(rawValue: raw) else { return false }
        return try itemRecord(branch)?.payload.closed != true
    }

    /// This Mac's unsent side of a conflict on the original: its pending intent, else a version it built that
    /// awaits confirmation. A credential bound here with no known version has its update recorded on no base
    /// before this (`prepareSyncConflicts`), so it has an intent.
    struct UnsentSide {
        let content: SyncItemContent
        /// The pending intent's base, or the built version's vector.
        let base: SyncVersionVector?
        /// The built version's digest; a pending intent has none.
        let digest: SyncDigest?
        let intent: Int64?
        let built: Int64?
        let encoded: Data?
        /// The decision mark of the intent or built version, which a version that consumes it keeps.
        var decision: SyncIntentDecision?
    }

    func ownUnsentSide(_ record: SyncItemRecord) throws -> UnsentSide? {
        var side = try unsentSide(record)
        if record.kind == .credential {
            // The mark `waitingSend` derives, a built decision's carried onto a later change included (#466 Fable R1-4 =
            // Astra R1-6).
            side?.decision = try waitingSend(record)?.decision
        } else if let intent = try pendingIntent(record.itemID)?.value {
            side?.decision = intent.decision
        } else {
            side?.decision = try builtVersion(record.itemID)?.value.decision
        }
        return side
    }

    private func unsentSide(_ record: SyncItemRecord) throws -> UnsentSide? {
        if let queued = try pendingIntent(record.itemID) {
            let intent = queued.value
            if intent.action == .delete {
                return UnsentSide(content: .tombstone, base: try intent.base?.vector(), digest: nil,
                                  intent: queued.sequence, built: nil, encoded: Data())
            }
            if record.kind == .group {
                guard let group = try ownGroup(record) else { return nil }
                return UnsentSide(content: .group(name: group.name, present: group.present), base: try intent.base?.vector(),
                                  digest: nil, intent: queued.sequence, built: nil, encoded: intent.revision)
            }
            guard let encoded = try encodedContent(intent, record: record) else { return nil }
            return UnsentSide(content: .credential(try SyncObjectCoding.storedCredential(encoded)),
                              base: try intent.base?.vector(), digest: nil, intent: queued.sequence, built: nil,
                              encoded: encoded)
        }
        guard let queued = try builtVersion(record.itemID) else { return nil }
        let built = try queued.value.version()
        guard let content = try? SyncItemContent(built) else { return nil }
        return UnsentSide(content: content, base: built.vector, digest: built.digest, intent: nil, built: queued.sequence,
                          encoded: built.content)
    }

    /// The automatic resolution of this Mac's side against every open conflicting version, when each allows one.
    private func automatic(_ record: SyncItemRecord, side: UnsentSide,
                           others: [SyncItemVersion]) throws -> (content: Data?, stricter: CredentialPermission?)? {
        let decisions = try others.map { SyncAutomaticResolution.decide(mine: side.content, theirs: try SyncItemContent($0)) }
        guard !decisions.isEmpty, decisions.allSatisfy({ $0 != nil }) else { return nil }
        switch decisions[0] {
        case .deletion?:
            return (nil, nil)
        case .group(let name, _)?:
            let present = decisions.contains { if case .group(_, true)? = $0 { true } else { false } }
            return (try SyncObjectCoding.encodeGroup(name: name, present: present), nil)
        case .credential(var own, _)?:
            let stricter = decisions.compactMap { decision -> CredentialPermission? in
                if case .credential(_, let permission)? = decision { return permission }
                return nil
            }.max { $0.strictness < $1.strictness }
            if let stricter { own.permission = stricter }
            return (try SyncObjectCoding.encode(own), stricter)
        case nil:
            return nil
        }
    }

    /// The content a branch carries: empty for a deletion; nil when it is over the writer's cap or refused by
    /// a reader, which makes the conflict local-only.
    func branchContent(_ side: UnsentSide, writer: DeviceID) throws -> Data? {
        if case .tombstone = side.content { return Data() }
        guard let encoded = side.encoded else { return nil }
        if side.built != nil { return encoded }
        guard Self.isValidContent(encoded),
              SyncWriterCap.fits(vectorCount: SyncWriterCap.vectorCount(base: side.base, writer: writer),
                                 contentCount: encoded.count) else { return nil }
        return encoded
    }
}

extension VaultStore {
    /// What a build's effect changes, in its transaction; returns the credentials whose row changed.
    func applySyncBuildEffect(_ tables: SyncTables, _ plan: SyncBuildPlan) throws -> [String] {
        switch plan.effect {
        case .none:
            return []
        case .branch(let origin):
            guard var record = try tables.itemRecord(origin) else { return [] }
            var branch = SyncItemRecord(itemID: plan.itemID, kind: .branch)
            branch.payload.createdHere = true
            try tables.save(branch)
            if let built = try tables.builtVersion(origin) { try tables.deleteOutbound(sequence: built.sequence) }
            record.payload.ownBranch = plan.itemID.rawValue
            try tables.save(record)
            guard let id = record.credentialID else { return [] }
            let published = try (record.payload.conflicts ?? []).map { try $0.version().digest.rawValue }
            let change = try updateSyncPermission(tables.db, credentialID: id) { state in
                for reason in state.reasons where reason.kind == .conflict && reason.isLocalOnly
                    && published.contains(reason.source) {
                    state.add(.conflict(source: reason.source, cap: reason.cap))
                }
            }
            return change?.changed == true ? [id] : []
        case .automatic(let stricter):
            guard var record = try tables.itemRecord(plan.itemID) else { return [] }
            let closed = try (record.payload.conflicts ?? []).map { try $0.version().digest.rawValue }
            record.payload.conflicts = nil
            // No open branch of this Mac's reaches here. A closed one stood for its side only while the intent this
            // consumed built on it (#466 Astra R2-1).
            record.payload.ownBranch = nil
            try tables.save(record)
            guard let id = record.credentialID else { return [] }
            let change = try updateSyncPermission(tables.db, credentialID: id) { state in
                closed.forEach { state.remove(.conflict, source: $0) }
                if let stricter { state.base = .strictest(state.base, [stricter]) }
            }
            return change?.changed == true ? [id] : []
        case .held(let effect):
            return try applyHeldBuildEffect(tables, plan, effect)
        }
    }

    /// Before building, in one transaction: a credential bound here with no known version and no intent that a
    /// conflict meets records its update on no base, as a local change would; a conflict whose unsent side is
    /// over the writer's cap or refused by a reader becomes local-only; and finished resolution plans go. An item
    /// that fails changes nothing and stops no other. Returns the credentials whose reasons changed, and the first
    /// failure.
    func prepareSyncConflicts(_ tables: SyncTables, writer: DeviceID) throws -> (changed: [String], failure: Error?) {
        var changed: [String] = []
        var failure: Error?
        let alone = { (body: () throws -> Void) throws in
            do {
                try tables.db.inSavepoint {
                    try body()
                    return .commit
                }
            } catch {
                guard tables.db.isInsideTransaction else { throw error }
                failure = failure ?? error
            }
        }
        for plan in try tables.resolutionPlans() {
            try alone { try finishResolutionPlan(tables, plan) }
        }
        for record in try tables.readableRecords(kind: .credential) where !(record.payload.conflicts ?? []).isEmpty {
            try alone {
                if let id = try prepareSyncConflict(tables, record, writer: writer) { changed.append(id) }
            }
        }
        return (changed, failure)
    }

    /// Prepares one credential a conflict meets; returns its ID when its reasons changed.
    private func prepareSyncConflict(_ tables: SyncTables, _ record: SyncItemRecord, writer: DeviceID) throws -> String? {
        guard let conflicts = record.payload.conflicts, let id = record.credentialID,
              try !tables.hasOpenOwnBranch(record) else { return nil }
        if try tables.pendingIntent(record.itemID) == nil, try tables.ownVersion(record) == nil,
           let row = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential) {
            try recordSyncUnknownUpdate(tables, record: record, row: row)
        }
        guard let side = try tables.ownUnsentSide(record), side.intent != nil,
              try tables.branchContent(side, writer: writer) == nil else { return nil }
        let sources = try conflicts.map { try $0.version().digest.rawValue }
        guard let reasons = try tables.boundRecord(credentialID: id)?.permission().reasons else { return nil }
        let published = reasons.filter { reason in reason.kind == .conflict && !reason.isLocalOnly }
        guard published.contains(where: { sources.contains($0.source) }) else { return nil }
        _ = try updateSyncPermission(tables.db, credentialID: id) { state in
            for reason in state.reasons where reason.kind == .conflict && sources.contains(reason.source) {
                state.add(.conflict(source: reason.source, cap: reason.cap, isLocalOnly: true))
            }
        }
        return id
    }

    /// The update a credential bound here with no known version publishes: its whole content on no base, with
    /// the permission its binding publishes.
    func recordSyncUnknownUpdate(_ tables: SyncTables, record: SyncItemRecord, row: CredentialRecord) throws {
        let state = try tables.boundRecord(credentialID: row.id)?.permission()
        let object = try row.snapshotCredential(key: try requireCredentialAuthenticationKey(), validating: false)
        let change = SyncIntentChange.update(revision: try SyncObjectCoding.encode(object),
                                             permission: state.map { $0.publishing($0.synced) }, recycledAt: row.deletedAt)
        try tables.record(SyncIntentReducer.reduce(nil, change, item: try tables.intentItem(record)), for: record)
    }
}

extension Vault {
    /// The pass before a build (`VaultStore.prepareSyncConflicts`), under the background exclusive change, when
    /// a conflict or a resolution plan is open. Returns the first item's failure.
    func prepareSyncConflicts(writer: DeviceID, permit: SyncPermit) throws -> Error? {
        let store = try store
        guard try store.readSyncTables({ tables in
            try !tables.resolutionPlans().isEmpty
                || tables.readableRecords(kind: .credential).contains { !($0.payload.conflicts ?? []).isEmpty }
        }) else { return nil }
        return try withSyncBackgroundChange { store in
            let (changed, failure) = try permit.checked {
                try store.writeSyncTables { try store.prepareSyncConflicts($0, writer: writer) }
            }
            return (failure, changed)
        }
    }

    /// Runs `body` under the exclusive change of `gate`, the background one unless the person's change needs
    /// the management one; an agent operation waits for the background change instead of failing. Every
    /// credential `body` reports changed then ends its pending requests and approvals and has its delivered
    /// files revoked, and the catalog changes.
    func withSyncBackgroundChange<T>(gate: AgentAccessGate.ChangeKind = .background,
                                     _ body: (VaultStore) throws -> (T, [String])) throws -> T {
        let deliveryManager = try fileDeliveryManager.get()
        let store = try store
        let wasPaused = try agentAccessGate.beginExclusiveChange(gate)
        var changed: [String] = []
        defer {
            for id in changed {
                brokerRequests.cancelPending(credentialID: id)
                approvalRequests.cancelPending(credentialID: id)
                deliveryManager.revoke(credentialID: id)
            }
            finishCredentialChange(wasPaused: wasPaused, snapshotChanged: !changed.isEmpty)
        }
        let (value, ids) = try body(store)
        changed = ids
        // A decision of the person's leaves a version to build, or lets one go that waited for it.
        if gate == .management { deviceState.syncChanges.announce() }
        return value
    }
}
