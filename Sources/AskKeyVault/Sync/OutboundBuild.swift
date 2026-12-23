import AskKeyDevices
import Foundation
import GRDB

/// What building needs from the sending path (credential-sync spec → Sending): its authority, this Mac's
/// admission and identity in the library, the newest epoch, whether a freeze holds content, and its counters.
/// The caller builds only after an applied complete fetch, under the newest epoch, with no Leave pending.
package struct SyncBuildContext {
    /// Checked around each transaction, inside its exclusive change if it takes one.
    package let permit: SyncPermit
    package let libraryID: SyncID
    package let writerAdmission: SyncDigest
    /// The newest epoch: each version is first written under it and sealed under it.
    package let epoch: UInt32
    package let identity: any DeviceIdentity
    /// Frozen for content: only restriction-only versions are built.
    package let frozen: Bool
    /// This Mac's next counter. It is asked for once per version, before the version's transaction
    /// and outside every lock, so it may write the Keychain mark; a counter whose transaction then
    /// finds nothing to build stays unused.
    package let nextCounter: () throws -> UInt64

    package init(permit: SyncPermit, libraryID: SyncID, writerAdmission: SyncDigest, epoch: UInt32,
                 identity: any DeviceIdentity, frozen: Bool, nextCounter: @escaping () throws -> UInt64) {
        self.permit = permit
        self.libraryID = libraryID
        self.writerAdmission = writerAdmission
        self.epoch = epoch
        self.identity = identity
        self.frozen = frozen
        self.nextCounter = nextCounter
    }

    var writer: DeviceID { DeviceID(messagePublicKey: identity.messagePublicKey) }
}

/// A build refused before anything is signed.
package enum SyncBuildError: Error, Equatable, Sendable {
    /// The context names another library than the stored binding.
    case otherLibrary
    /// The counter is not above this Mac's own entry in the version it replaces.
    case staleCounter
}

/// The writer's cap (credential-sync spec → Sealed records; decision Q1). A version with new content is
/// built only if its `inner` fits `cap − 4` bytes with 32 KiB to spare, room for a 1,024-entry vector,
/// two `resolves` digests and the longest recycle, expiry and permission values, so every later version
/// that reuses the content (restriction-only, Keep, Discard, a resolution, a rewrap) fits too. The cap
/// never changes after the first release.
package enum SyncWriterCap {
    /// The largest padded size a writer uses: 32 MiB.
    package static let paddedCount = SyncSealing.maximumPaddedCount
    package static let reserve = 32 * 1_024
    /// ADR 0015's signature pair.
    static let pairByteCount = 3_373

    /// `inner`'s size for a version with this vector, `resolves` count and content.
    static func innerCount(vectorCount: Int, resolvesCount: Int, contentCount: Int) -> Int {
        let header = 1 + 1 + 16 + 16 + 16 + 16 + 32 + 4 + 8
        return header + 2 + vectorCount * 24 + 1 + resolvesCount * 32 + 2 + 4 + contentCount + pairByteCount
    }

    /// Whether the body of such a version goes into an asset, which may take long to upload.
    static func usesAsset(vectorCount: Int, resolvesCount: Int, contentCount: Int) -> Bool {
        usesAsset(innerCount: innerCount(vectorCount: vectorCount, resolvesCount: resolvesCount, contentCount: contentCount))
    }

    static func usesAsset(innerCount: Int) -> Bool { SyncSealing.usesAsset(sealedCount: sealedCount(innerCount: innerCount)) }

    static func sealedCount(innerCount: Int) -> Int {
        (SyncSealing.paddedCount(innerCount: innerCount) ?? SyncSealing.maximumPaddedCount) + SyncSealing.overhead
    }

    static func fits(vectorCount: Int, contentCount: Int) -> Bool {
        innerCount(vectorCount: vectorCount, resolvesCount: 0, contentCount: contentCount) + reserve <= paddedCount - 4
    }

    /// The entries the writer's version has: the base's, plus the writer's own unless the base has it.
    static func vectorCount(base: SyncVersionVector?, writer: DeviceID) -> Int {
        guard let base else { return 1 }
        return base.entries.count + (base.counter(for: writer) > 0 ? 0 : 1)
    }
}

/// One version to build for an item, decided from stored state alone.
struct SyncBuildPlan {
    let itemID: SyncID
    let kind: SyncItemKind
    let base: SyncVersionVector?
    let contentFormat: UInt16
    let content: Data
    let restrictionOnly: Bool
    /// The outbound row the build clears: the intent it builds or the plan it ends; a restriction-only build
    /// keeps its intent unless it carries all of it.
    let clears: Int64?
    /// A branch's original (credential-sync spec → Conflicts); nil for credentials and groups.
    var originID: SyncID?
    /// A resolution's or a cleanup tombstone's two digests.
    var resolves: [SyncDigest] = []
    /// A version re-signed with the vector it already has, which takes no counter: a branch made from a
    /// version this Mac built.
    var vector: SyncVersionVector?
    /// What the build changes beside the version it stores (`ConflictBuild.swift`).
    var effect: SyncBuildEffect = .none
    /// The decision mark of the intent it builds (`HeldModel.swift`).
    var decision: SyncIntentDecision?
    /// Whether the intent it builds changed only the permission or recycle state, and whether it chose its
    /// permission.
    var withoutRevision = false
    var choosesPermission = false
    /// The intent that a restriction-only version leaves behind when it replaces a version awaiting confirmation: what
    /// that one carried goes back into it.
    var keeps: SyncIntent?
}

/// Building at send time (credential-sync spec → Sending → Intents, Counters; Restriction-only
/// versions). T10b calls it after an applied complete fetch. Building takes the content from the
/// intent's revision, or its base version, with the intent's permission and recycle state; assigns a
/// counter; signs; stores the built version and clears the intent, in one transaction per version. A
/// frozen Mac, an item with a hold or collision open, and content over the writer's cap or refused by
/// a reader publish only a restriction (`OutboundRestriction.swift`), and their intent stays. An item
/// with a hold that stops every build builds nothing. A version awaiting confirmation stops none: what
/// is built replaces it (`OutboundReplacing.swift`).
extension Vault {
    /// Builds every version due, in queue order, and returns them for the send. When an item fails, the others
    /// still build, and the first failure is thrown at the end; `syncSendsDue()` then lists what was built.
    @discardableResult
    package func buildSyncVersions(_ context: SyncBuildContext) throws -> [SyncBuiltVersion] {
        try buildSyncVersions(context, conflictsOnly: false)
    }

    /// Receiving's last step (credential-sync spec → Receiving, step 7): builds only the branches from the unsent
    /// sides of conflicts, or the automatic resolution where one makes the branch unnecessary. The receiver calls it
    /// at the end of an applied pass; `buildSyncVersions` builds the rest.
    @discardableResult
    package func buildSyncConflictSides(_ context: SyncBuildContext) throws -> [SyncBuiltVersion] {
        try buildSyncVersions(context, conflictsOnly: true)
    }

    private func buildSyncVersions(_ context: SyncBuildContext, conflictsOnly: Bool) throws -> [SyncBuiltVersion] {
        let store = try store
        let now = currentDate
        let writer = context.writer
        try store.readSyncTables { tables in
            guard try tables.boundLibraryID() == context.libraryID else { throw SyncBuildError.otherLibrary }
        }
        // One item that fails to build stops only itself (#459 Fable R1-6), the pass before the build and an outbound
        // row that does not open included (#467 Astra R1-4): every other item still builds, each in its own
        // transaction, and the first failure is thrown once the pass ends. What was built stays committed, and
        // `syncSendsDue()` lists it. The counter source failing stops the pass, as nothing can be signed, and so does
        // the permit's end.
        var failure: Error? = try prepareSyncConflicts(writer: writer, permit: context.permit)
        let candidates = try store.readSyncTables { tables in
            if conflictsOnly { return try tables.itemsInConflict() }
            var candidates: [SyncID] = try tables.pendingIntents().map { try $0.value.item }
            candidates += try tables.refusedOutboundItems()
            candidates += try tables.heldCandidates()
            candidates += try tables.hiddenRepublishCandidates(now: now)
            candidates += try tables.conflictCandidates()
            // A frozen Mac sends no content, so what a version built before the freeze restricts goes out alone.
            if context.frozen { candidates += try tables.builtVersions().map { try $0.value.version().itemID } }
            var seen = Set<SyncID>()
            return candidates.filter { seen.insert($0).inserted }
        }
        let plan = { (tables: SyncTables, itemID: SyncID) throws -> SyncBuildPlan? in
            let plan = try tables.buildPlan(itemID, writer: writer, frozen: context.frozen, now: now)
            return conflictsOnly && plan?.effect.decidesConflict != true ? nil : plan
        }
        var built: [SyncBuiltVersion] = []
        for itemID in candidates {
            let first: SyncBuildPlan?
            do {
                first = try store.readSyncTables { try plan($0, itemID) }
            } catch {
                failure = failure ?? error
                continue
            }
            guard let first else { continue }
            let counter = try context.nextCounter()
            let step = { (store: VaultStore) throws -> (SyncBuiltVersion?, [String]) in
                try context.permit.checked {
                    try store.writeSyncTables { tables in
                        guard let plan = try plan(tables, itemID) else { return (nil, []) }
                        let version = try tables.build(plan, counter: counter, context: context, now: now)
                        return (version, try store.applySyncBuildEffect(tables, plan))
                    }
                }
            }
            do {
                // An effect that changes a credential's reasons runs under the background exclusive change.
                let version = first.effect.changesReasons ? try withSyncBackgroundChange(step) : try step(store).0
                if let version { built.append(version) }
            } catch let ended as SyncTransportError {
                throw ended
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
        return built
    }
}

extension SyncTables {
    /// What to build for the item now, or nil.
    func buildPlan(_ itemID: SyncID, writer: DeviceID, frozen: Bool, now: Date) throws -> SyncBuildPlan? {
        guard let record = try itemRecord(itemID) ?? heldGroupRecord(itemID), try !holdStopsBuilds(record), try !isLeftOver(record)
        else { return nil }
        if let plan = try heldBuildPlan(record, writer: writer, frozen: frozen) { return plan }
        // A version awaiting confirmation that a conflict on the original meets is never confirmed: CloudKit
        // holds the other side, so it becomes this Mac's branch first (`ConflictBuild.swift`).
        if let plan = try conflictPlan(record, writer: writer, frozen: frozen) { return plan }
        let queued = try pendingIntent(itemID), awaited = try awaitedVersion(record)
        if queued == nil, awaited == nil { return try hiddenRepublish(record, now: now) }
        // A version that awaits confirmation, and no change since: the send offers it again.
        if queued == nil, !frozen { return nil }
        // Any later change replaces it.
        guard let intent = try awaited.map({ try unsentChange(record, queued?.value, over: $0) }) ?? queued?.value else { return nil }
        // Keep Both saves the new item before the resolution (`ResolutionPlan.swift`).
        if try waitsForNewItem(record, intent: intent) { return nil }
        let base = try intent.base?.vector()
        let resolves = try intent.resolutionDigests()
        if try intent.itemKind == .group {
            // Groups confer no authority: they wait while frozen, and a conflict is the resolution's.
            guard !frozen, (record.payload.conflicts ?? []).isEmpty, let revision = intent.revision else { return nil }
            return SyncBuildPlan(itemID: itemID, kind: .group, base: base, contentFormat: SyncItemVersion.contentFormat,
                                 content: revision, restrictionOnly: false, clears: queued?.sequence, resolves: resolves)
        }
        // Only a delete builds for a credential deleted here for good.
        if intent.action != .delete, try record.payload.deleted == true || !rowExists(record) { return nil }
        // A resolution builds while other branches of its original stay open, each decided by its own
        // resolution on top of it (Fable R1-7, Astra R1-5); a hold, a collision or a conflict on the original
        // still waits.
        let waits: Bool
        if intent.resolves != nil {
            waits = try blocksResolution(record)
        } else if try awaited?.restrictionOnly == false || isCoveringIntent(intent) {
            // What replaces a version may go where that one could.
            waits = try blocksCovering(record)
        } else {
            waits = try hasOpenDecision(record)
        }
        if !frozen, !waits {
            if intent.action == .delete {
                return SyncBuildPlan(itemID: itemID, kind: .credential, base: base,
                                     contentFormat: SyncItemVersion.tombstoneFormat, content: Data(), restrictionOnly: false,
                                     clears: queued?.sequence, resolves: resolves, decision: intent.decision)
            }
            let vectorCount = SyncWriterCap.vectorCount(base: base, writer: writer)
            if let content = try encodedContent(intent, record: record), Self.isValidContent(content),
               SyncWriterCap.fits(vectorCount: vectorCount, contentCount: content.count) {
                if SyncWriterCap.usesAsset(vectorCount: vectorCount, resolvesCount: resolves.count, contentCount: content.count) {
                    // The restriction goes first, and the content once CloudKit has that.
                    switch try restriction(record, change: intent, rule: .beforeContent, now: now) {
                    case .build(let plan): return plan
                    case .awaitsConfirmation: return nil
                    case .none: break
                    }
                }
                return SyncBuildPlan(itemID: itemID, kind: .credential, base: base,
                                     contentFormat: SyncItemVersion.contentFormat, content: content, restrictionOnly: false,
                                     clears: queued?.sequence, resolves: resolves, decision: intent.decision,
                                     withoutRevision: intent.revision == nil,
                                     choosesPermission: intent.choosesPermission == true)
            }
        }
        guard case .build(let plan) = try restriction(record, change: intent, rule: frozen ? .frozen : .undecided, now: now) else {
            return nil
        }
        return plan
    }

    /// The content a full build of a credential intent carries: its revision, or its base version's
    /// content, with the intent's permission and recycle state. Nil when it has neither.
    func encodedContent(_ intent: SyncIntent, record: SyncItemRecord) throws -> Data? {
        var object: BackupSnapshot.Credential
        if let revision = intent.revision {
            object = try SyncObjectCoding.storedCredential(revision)
        } else if let mine = try ownCredentialObject(record) {
            object = mine
        } else {
            return nil
        }
        if let permission = intent.permission { object.permission = permission }
        object.deletedAt = try Self.recycleTime(intent.recycledAt)
        return try SyncObjectCoding.encode(object)
    }

    /// Whether a reader would take this credential object; content it refuses stays local.
    static func isValidContent(_ content: Data) -> Bool {
        (try? SyncObjectCoding.credential(content)) != nil
    }

    /// An intent's recycle time; one that does not parse is refused, never published as not recycled.
    static func recycleTime(_ recycledAt: String?) throws -> Date? {
        try recycledAt.map {
            guard let date = sharedDateFormatter.date(from: $0) else {
                throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
            }
            return date
        }
    }

    private func rowExists(_ record: SyncItemRecord) throws -> Bool {
        guard let id = record.credentialID else { return false }
        return try CredentialRecord.exists(db, key: id)
    }

    /// Signs the planned version with a fresh counter and stores it awaiting confirmation; a full build
    /// clears its intent in the same transaction. The context must name the bound library, and the
    /// counter must be above this Mac's entry in the version replaced, or nothing is signed.
    func build(_ plan: SyncBuildPlan, counter: UInt64, context: SyncBuildContext, now: Date) throws -> SyncBuiltVersion {
        guard try boundLibraryID() == context.libraryID else { throw SyncBuildError.otherLibrary }
        let me = context.writer
        let vector: SyncVersionVector
        if let fixed = plan.vector {
            vector = fixed
        } else {
            guard counter > plan.base?.counter(for: me) ?? 0 else { throw SyncBuildError.staleCounter }
            vector = try plan.base?.setting(me, to: counter) ?? SyncVersionVector([me: counter])
        }
        let version = try SyncItemVersion.make(
            kind: plan.kind, libraryID: context.libraryID, itemID: plan.itemID, originID: plan.originID,
            writerAdmission: context.writerAdmission, firstEpoch: context.epoch, writtenAt: now, vector: vector,
            resolves: plan.resolves.sorted(), contentFormat: plan.contentFormat, content: plan.content,
            identity: context.identity)
        let superseded = try builtVersion(plan.itemID)
        // What was sent into an earlier library is not in this one's zone.
        let earlier = try superseded.flatMap { try $0.value.version().libraryID == context.libraryID ? $0.value : nil }
        let built = SyncBuiltVersion(bytes: version.bytes, epoch: context.epoch, restrictionOnly: plan.restrictionOnly,
                                     decision: plan.decision, withoutRevision: plan.withoutRevision ? true : nil,
                                     choosesPermission: plan.choosesPermission ? true : nil,
                                     sentEpochs: earlier?.sentEpochs,
                                     // CloudKit never confirmed the version replaced, so what that one was built on counts.
                                     baseCounter: superseded.map { $0.value.baseCounter } ?? plan.base?.counter(for: me),
                                     replaced: try earlier?.unconfirmed())
        if let superseded { try deleteOutbound(sequence: superseded.sequence) }
        try saveBuilt(built, itemID: plan.itemID)
        if let sequence = plan.clears { try deleteOutbound(sequence: sequence) }
        if let kept = plan.keeps { try saveIntent(kept) }
        try republishDominatedBranches(of: version)
        return built
    }
}
