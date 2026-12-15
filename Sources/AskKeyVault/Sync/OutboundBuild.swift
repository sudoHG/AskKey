import AskKeyDevices
import Foundation
import GRDB

/// What building needs from the sending path (credential-sync spec → Sending): this Mac's admission
/// and identity in the library, the newest epoch, whether a freeze holds content, and its counters.
/// The caller builds only after an applied complete fetch, under the newest epoch, with no Leave pending.
package struct SyncBuildContext {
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

    package init(libraryID: SyncID, writerAdmission: SyncDigest, epoch: UInt32, identity: any DeviceIdentity,
                 frozen: Bool, nextCounter: @escaping () throws -> UInt64) {
        self.libraryID = libraryID
        self.writerAdmission = writerAdmission
        self.epoch = epoch
        self.identity = identity
        self.frozen = frozen
        self.nextCounter = nextCounter
    }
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

    static func fits(vectorCount: Int, contentCount: Int) -> Bool {
        innerCount(vectorCount: vectorCount, resolvesCount: 0, contentCount: contentCount) + reserve <= paddedCount - 4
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
    /// The intent the build clears; a restriction-only build keeps it.
    let clears: Int64?
}

/// Building at send time (credential-sync spec → Sending → Intents, Counters; Restriction-only
/// versions). T10b calls it after an applied complete fetch. Building takes the content from the
/// intent's revision, or its base version, with the intent's permission and recycle state; assigns a
/// counter; signs; stores the built version and clears the intent, in one transaction per version. A
/// frozen Mac, an item with a hold, conflict or collision open, and content over the writer's cap
/// publish only a restriction, as this Mac's applied version with only its permission, recycle state
/// or expiry tightened, and their intent stays. A Hide intent over an applied version without Hidden
/// publishes Hidden the same way. An item with a version awaiting confirmation builds nothing more.
extension Vault {
    /// Builds every version due, in queue order, and returns them for the send.
    @discardableResult
    package func buildSyncVersions(_ context: SyncBuildContext) throws -> [SyncBuiltVersion] {
        let store = try store
        let now = currentDate
        let candidates = try store.readSyncTables { tables in
            try tables.pendingIntents().map { try $0.value.item } + tables.hiddenRepublishCandidates(now: now)
        }
        var built: [SyncBuiltVersion] = []
        for itemID in candidates {
            guard try store.readSyncTables({ try $0.buildPlan(itemID, frozen: context.frozen, now: now) }) != nil
            else { continue }
            let counter = try context.nextCounter()
            if let version = try store.writeSyncTables({ tables -> SyncBuiltVersion? in
                guard let plan = try tables.buildPlan(itemID, frozen: context.frozen, now: now) else { return nil }
                return try tables.build(plan, counter: counter, context: context, now: now)
            }) {
                built.append(version)
            }
        }
        return built
    }

    /// The credentials whose pending content is over the writer's cap: they stay local, listed as too
    /// large to sync, and publish only their restrictions.
    package func syncCredentialsTooLarge() throws -> [String] {
        try store.readSyncTables { tables in
            try tables.pendingIntents().compactMap { queued in
                let intent = queued.value
                guard intent.kind == SyncItemKind.credential.rawValue, let id = intent.credentialID,
                      let record = try tables.itemRecord(try intent.item),
                      let content = try tables.fullContent(intent, record: record) else { return nil }
                let vectorCount = (try intent.base?.vector().entries.count ?? 0) + 1
                return SyncWriterCap.fits(vectorCount: vectorCount, contentCount: content.count) ? nil : id
            }
        }
    }
}

extension SyncTables {
    /// What to build for the item now, or nil.
    func buildPlan(_ itemID: SyncID, frozen: Bool, now: Date) throws -> SyncBuildPlan? {
        guard let record = try itemRecord(itemID), try !awaitsConfirmation(record) else { return nil }
        guard let queued = try pendingIntent(itemID) else { return try hiddenRepublish(record, now: now) }
        let intent = queued.value
        let base = try intent.base?.vector()
        if try intent.itemKind == .group {
            // Groups confer no authority: they wait while frozen, and a conflict is the resolution's.
            guard !frozen, (record.payload.conflicts ?? []).isEmpty, let revision = intent.revision else { return nil }
            return SyncBuildPlan(itemID: itemID, kind: .group, base: base, contentFormat: SyncItemVersion.contentFormat,
                                 content: revision, restrictionOnly: false, clears: queued.sequence)
        }
        if !frozen, try !hasOpenDecision(record) {
            if intent.action == .delete {
                return SyncBuildPlan(itemID: itemID, kind: .credential, base: base,
                                     contentFormat: SyncItemVersion.tombstoneFormat, content: Data(), restrictionOnly: false,
                                     clears: queued.sequence)
            }
            if let content = try fullContent(intent, record: record),
               SyncWriterCap.fits(vectorCount: (base?.entries.count ?? 0) + 1, contentCount: content.count) {
                return SyncBuildPlan(itemID: itemID, kind: .credential, base: base,
                                     contentFormat: SyncItemVersion.contentFormat, content: content, restrictionOnly: false,
                                     clears: queued.sequence)
            }
        }
        return try restriction(record, intent: intent, now: now)
    }

    /// The content a full build of a credential intent carries: its revision, or its base version's
    /// content, with the intent's permission and recycle state. Nil when it has neither, or when a
    /// reader would refuse it, so it stays local.
    func fullContent(_ intent: SyncIntent, record: SyncItemRecord) throws -> Data? {
        var object: BackupSnapshot.Credential
        if let revision = intent.revision {
            object = try SyncObjectCoding.storedCredential(revision)
        } else if let mine = try ownCredentialObject(record) {
            object = mine
        } else {
            return nil
        }
        if let permission = intent.permission { object.permission = permission }
        object.deletedAt = intent.recycledAt.flatMap { sharedDateFormatter.date(from: $0) }
        let content = try SyncObjectCoding.encode(object)
        return (try? SyncObjectCoding.credential(content)) == nil ? nil : content
    }

    /// Whether a version built here awaits confirmation and no applied arrival has superseded it.
    /// A superseded one, which CloudKit must already hold for another Mac to have built on it, gives
    /// way to the next build.
    private func awaitsConfirmation(_ record: SyncItemRecord) throws -> Bool {
        guard let built = try builtVersion(record.itemID)?.value.version() else { return false }
        return try ownVersion(record)?.digest == built.digest
    }

    /// Whether a hold, conflict or collision is open on the credential item, whose decision a
    /// resolution or Keep publishes instead.
    private func hasOpenDecision(_ record: SyncItemRecord) throws -> Bool {
        if record.payload.permission?.hasOpenDecision == true || !(record.payload.conflicts ?? []).isEmpty { return true }
        if try branchRecords(origin: record.itemID).contains(where: { $0.payload.closed != true }) { return true }
        return try !collisions(on: record.itemID).isEmpty || !undecidedHolds(on: record.itemID).isEmpty
    }

    /// A restriction-only version: this Mac's applied credential version with only its permission
    /// made stricter, a recycle added or its expiry shortened, to what the intent (or an outstanding
    /// Hide) asks for. Nil when the item was never published or nothing tightens; queued content
    /// never goes into it.
    private func restriction(_ record: SyncItemRecord, intent: SyncIntent?, hidden: Bool = false,
                             now: Date) throws -> SyncBuildPlan? {
        guard let applied = try record.payload.applied?.version(), applied.kind == .credential,
              case .credential(var object)? = try? SyncItemContent(applied) else { return nil }
        let original = object
        let permission = hidden ? CredentialPermission.hidden : intent?.permission
        if let permission, permission.strictness > object.permission.strictness { object.permission = permission }
        if object.deletedAt == nil, let intent {
            if intent.action == .delete {
                object.deletedAt = now
            } else if let recycled = intent.recycledAt.flatMap({ sharedDateFormatter.date(from: $0) }) {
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
    private func hiddenRepublish(_ record: SyncItemRecord, now: Date) throws -> SyncBuildPlan? {
        guard record.kind == .credential, let state = record.payload.permission,
              let applied = try record.payload.applied?.version(),
              case .credential(let object)? = try? SyncItemContent(applied),
              state.needsHiddenPublished(over: object.permission) else { return nil }
        return try restriction(record, intent: nil, hidden: true, now: now)
    }

    /// The items whose outstanding Hide intent needs Hidden published over their applied version.
    func hiddenRepublishCandidates(now: Date) throws -> [SyncID] {
        try itemRecords(kind: .credential).filter { record in
            try pendingIntent(record.itemID) == nil && hiddenRepublish(record, now: now) != nil
        }.map(\.itemID)
    }

    /// Signs the planned version with a fresh counter and stores it awaiting confirmation; a full build
    /// clears its intent in the same transaction.
    func build(_ plan: SyncBuildPlan, counter: UInt64, context: SyncBuildContext, now: Date) throws -> SyncBuiltVersion {
        let me = DeviceID(messagePublicKey: context.identity.messagePublicKey)
        let vector = try plan.base?.setting(me, to: counter) ?? SyncVersionVector([me: counter])
        let version = try SyncItemVersion.make(
            kind: plan.kind, libraryID: context.libraryID, itemID: plan.itemID, originID: nil,
            writerAdmission: context.writerAdmission, firstEpoch: context.epoch, writtenAt: now, vector: vector,
            resolves: [], contentFormat: plan.contentFormat, content: plan.content, identity: context.identity)
        let built = SyncBuiltVersion(bytes: version.bytes, epoch: context.epoch, restrictionOnly: plan.restrictionOnly)
        if let superseded = try builtVersion(plan.itemID) { try deleteOutbound(sequence: superseded.sequence) }
        try saveBuilt(built, itemID: plan.itemID)
        if let sequence = plan.clears { try deleteOutbound(sequence: sequence) }
        return built
    }
}
