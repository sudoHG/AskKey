import AskKeyDevices
import Foundation

/// What a version lets the other Macs do: its permission, its recycle state and its expiry.
struct SyncVersionLimits: Codable, Equatable, Sendable {
    let permission: CredentialPermission
    let isRecycled: Bool
    let expiresAt: Date?

    /// A deletion is stricter than any content, and nothing is stricter than a deletion.
    static let deletion = SyncVersionLimits(permission: .hidden, isRecycled: true, expiresAt: .distantPast)

    func isStricter(than other: SyncVersionLimits) -> Bool {
        permission.strictness > other.permission.strictness || (isRecycled && !other.isRecycled)
            || expiresAt.map { expiry in other.expiresAt.map { expiry < $0 } ?? true } ?? false
    }
}

extension SyncVersionLimits {
    init(_ credential: BackupSnapshot.Credential) {
        self.init(permission: credential.permission, isRecycled: credential.deletedAt != nil, expiresAt: credential.expiresAt)
    }

    /// Nil for a group, and for a cleanup, which only closes a branch.
    init?(_ version: SyncItemVersion) throws {
        if let credential = try SyncTables.credential(of: version) {
            self.init(credential)
        } else if version.contentFormat == SyncItemVersion.tombstoneFormat, version.meaning != .cleanup {
            self = .deletion
        } else {
            return nil
        }
    }
}

/// A version of this Mac's that was handed to the transport and never confirmed, and that a later one replaced here.
/// CloudKit may have it until it confirms that one (credential-sync spec → Sending → Unconfirmed versions).
package struct SyncReplacedVersion: Codable, Equatable, Sendable {
    let limits: SyncVersionLimits?
    let firstEpoch: UInt32
    let name: String?
    /// For Credentials to Change (`ExposureEntries.swift`).
    let values: [SyncComponentFingerprint]

    init(_ version: SyncItemVersion) throws {
        let credential = try SyncTables.credential(of: version)
        (limits, firstEpoch, name) = (try SyncVersionLimits(version), version.firstEpoch, credential?.name)
        values = SyncTables.fingerprints(credential?.components ?? [])
    }
}

extension SyncBuiltVersion {
    /// Every version of the item that CloudKit may have and has not confirmed: the ones this one replaced, and this one
    /// itself once a send has carried it.
    func unconfirmed() throws -> [SyncReplacedVersion] {
        guard handedOver == true, case let own = try SyncReplacedVersion(version()), replaced?.contains(own) != true else {
            return replaced ?? []
        }
        return (replaced ?? []) + [own]
    }

    /// The vector of what this Mac built it on, as far as CloudKit had confirmed that then: without the entry of its own
    /// that says nothing about what it has seen. Nil when it built it on nothing.
    func baseVector() throws -> SyncVersionVector? {
        let version = try version()
        var counters = Dictionary(uniqueKeysWithValues: version.vector.entries.map { ($0.device, $0.counter) })
        counters[version.writerDevice] = baseCounter.flatMap { $0 > 0 ? $0 : nil }
        return counters.isEmpty ? nil : try SyncVersionVector(counters)
    }
}

/// A later change to an item of which CloudKit has not confirmed the last version (credential-sync spec → Sending →
/// Unconfirmed versions). The change replaces that version, on everything that either of them saw.
extension SyncTables {
    /// The item's version built here that awaits confirmation, unless the applied version has taken it in.
    func awaitedVersion(_ record: SyncItemRecord) throws -> SyncBuiltVersion? {
        guard let built = try builtVersion(record.itemID)?.value else { return nil }
        guard let applied = try record.payload.applied?.version() else { return built }
        return try applied.vector.compare(built.version().vector) == .dominates ? nil : built
    }

    /// What this Mac still has to publish of the item, as one intent: `intent`, made after `awaited` or beside it, with
    /// what `awaited` carries that the change leaves alone, its content, its decision and the pair it resolves. A second
    /// resolution has a pair of its own. Without an `intent`, it is `awaited` alone. Its base is the maximum of
    /// everything that this Mac has of the item, so what is built on it dominates `awaited`, wherever that is.
    func unsentChange(_ record: SyncItemRecord, _ intent: SyncIntent?, over awaited: SyncBuiltVersion) throws -> SyncIntent? {
        guard var change = try record.kind == .credential ? waitingSend(record) : intent else { return nil }
        let version = try awaited.version()
        if change.resolves == nil, !version.resolves.isEmpty { change.resolves = version.resolves.map(\.rawValue) }
        var vector = version.vector
        for seen in [try change.base?.vector(), try record.payload.applied?.version().vector] {
            if let seen { vector = try vector.merged(with: seen) }
        }
        change.base = SyncVersionReference(digest: change.base.flatMap { SyncDigest(rawValue: $0.digest) } ?? version.digest, vector: vector)
        return change
    }

    /// Whether a restriction or a deletion has been recorded since that this version does not carry, so that it must not
    /// reach CloudKit any more. For the branch that stands for this Mac's side of a conflict, it is recorded on the
    /// original. An expiry counts only where the change carries content: any other keeps the version's own.
    func isSuperseded(_ built: SyncBuiltVersion, _ version: SyncItemVersion) throws -> Bool {
        var original = version.itemID
        if version.kind == .branch {
            guard let origin = version.originID, try itemRecord(origin)?.payload.ownBranch == version.itemID.rawValue else { return false }
            original = origin
        }
        guard let said = try SyncVersionLimits(version), let intent = try pendingIntent(original)?.value else { return false }
        if intent.action == .delete { return said != .deletion && !(built.restrictionOnly && said.isRecycled) }
        // Of a local-only conflict, only a Hide leaves this Mac, over the other side. The rest says nothing of that one.
        let isLocalOnly = try itemRecord(original).flatMap(localOnlySide) != nil
        let expiry = try isLocalOnly ? nil : intent.revision.map { try SyncObjectCoding.storedCredential($0).expiresAt }
        return SyncVersionLimits(permission: intent.permission ?? said.permission, isRecycled: !isLocalOnly && intent.recycledAt != nil,
                                 expiresAt: expiry ?? said.expiresAt).isStricter(than: said)
    }

    /// Whether the other Macs are to get this before any content: a deletion, or something stricter than what CloudKit has
    /// of the `original`, or may have of the item.
    func restricts(_ limits: SyncVersionLimits?, original: SyncID, unconfirmed: [SyncReplacedVersion]) throws -> Bool {
        guard let limits, limits != .deletion else { return limits != nil }
        let applied = try itemRecord(original)?.payload.applied?.version()
        return ([try applied.flatMap(SyncVersionLimits.init)] + unconfirmed.map(\.limits)).contains { theirs in
            theirs.map(limits.isStricter) ?? false
        }
    }
}

extension Vault {
    /// Whether one of these versions, which a send carries, must not reach CloudKit any more: a restriction or a deletion
    /// has been recorded over it, or a decision has taken it back.
    package func hasSupersededSend(_ sends: [SyncQueuedSend]) throws -> Bool {
        try store.readSyncTables { tables in
            try sends.contains { send in
                try tables.ifReadable {
                    guard let built = try tables.builtVersion(send.itemID)?.value, case let version = try built.version(),
                          version.digest == send.digest else { return true }
                    return try tables.isSuperseded(built, version)
                } ?? false
            }
        }
    }

    /// Whether the next build makes a restriction or a deletion. It asks what the build would make of each change, so one
    /// that waits for a decision does not count.
    package func hasRestrictionToBuild(as writer: DeviceID, frozen: Bool) throws -> Bool {
        let now = currentDate
        return try store.readSyncTables { tables in
            for sequence in try tables.outboundSequences() {
                let restricts = try autoreleasepool {
                    try tables.ifReadable {
                        guard let (itemID, payload) = try tables.outboundRow(sequence), payload.intent != nil,
                              let plan = try tables.buildPlan(itemID, writer: writer, frozen: frozen, now: now) else { return false }
                        return try tables.restricts(plan)
                    }
                }
                if restricts == true { return true }
            }
            return false
        }
    }

    /// The items of the bound library whose newest record in CloudKit is wrapped under an older epoch than `epoch`, whoever
    /// wrapped it. A lost answer leaves one when the epoch changed meanwhile, and so does a server that returns an older copy.
    package func syncItemsWrapped(before epoch: UInt32) throws -> [SyncID] {
        try store.readSyncTables { tables in
            guard let library = try tables.boundLibraryID()?.rawValue else { return [] }
            return try tables.scannedRecords().readable.filter { record in
                record.payload.server.map { $0.library == library && $0.wrapEpoch < epoch } ?? false
            }.map(\.itemID)
        }
    }
}

private extension SyncTables {
    func restricts(_ plan: SyncBuildPlan) throws -> Bool {
        // A deletion. A cleanup is built before the change that waits behind it, which is not known here, so it counts too.
        guard plan.contentFormat != SyncItemVersion.tombstoneFormat else { return true }
        guard plan.kind != .group else { return false }
        return try restricts(SyncVersionLimits(SyncObjectCoding.storedCredential(plan.content)), original: plan.originID ?? plan.itemID,
                             unconfirmed: builtVersion(plan.itemID)?.value.unconfirmed() ?? [])
    }
}
