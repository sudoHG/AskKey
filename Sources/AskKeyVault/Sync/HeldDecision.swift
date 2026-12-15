import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// The person's choice for a version held from a removed Mac (credential-sync spec → Holds).
package enum SyncHoldChoice: Equatable, Sendable {
    case keep
    case discard
}

/// A version held from an ended admission that the person decides: changes from a removed Mac. A group's hold
/// has no prompt: its Discard is automatic (`HeldBuild.swift`).
package struct SyncHold: Equatable, Sendable {
    package enum Kind: Equatable, Sendable { case credential, branch }

    /// The held version's record: the credential's item, or the branch's.
    package let itemID: SyncID
    package let digest: SyncDigest
    package let kind: Kind
    /// A branch's original.
    package let originID: SyncID?
    /// This Mac's credential of the item, or of the branch's original.
    package let credentialID: String?
    /// The name the held version carries; nil for a deletion.
    package let name: String?
    /// The removed Mac that wrote it.
    package let otherWriter: DeviceID
    /// This Mac had applied it: its credential is withdrawn, Hidden, until the person decides.
    package let isWithdrawn: Bool
    /// A send of this Mac's waits with it: a pending change, or a version built here awaiting confirmation.
    package let hasWaitingSend: Bool
    /// False for a branch whose original this Mac holds no version of yet (#455 Fable R2-1).
    package let isReady: Bool
    /// Keep is offered only while the held content still validates.
    package let choices: [SyncHoldChoice]
    /// What the person decides on: the held version and this Mac's side, its unsent change included. A choice
    /// passes the hold back, and is refused with `changed` if this changed, as a conflict's choice is.
    package let token: Data
}

/// Keep and Discard (credential-sync spec → Holds; Where the gates apply: management session and fresh system
/// authentication). Each is written with its version's intent in one transaction under the management exclusive
/// change that marks the `sync_held` row decided, with the base its covering version builds on, so the same
/// digest arriving again is ignored and a replay finds nothing open. The build adds the fresh entry, so once
/// confirmed the covering version dominates the held one everywhere. Only Keep re-signs withdrawn content.
///
/// - Credential, Keep: the held content is validated again and becomes the credential here, as Keep the Other's
///   takes the other side; it is published as this Mac's version. A waiting change of content, or a deletion,
///   becomes a branch built after it; one of only the permission or recycle state folds into it.
/// - Credential, Discard: this Mac's newest eligible version, its waiting send if any, or a tombstone
///   (`HeldDiscard.swift`). A withdrawn credential returns to its eligible fallback, or to the Recycle Bin.
/// - Branch: Keep resolves as Keep the Other's, Discard as Keep This Mac's, through the resolution plans.
extension Vault {
    package func syncHolds() throws -> [SyncHold] {
        try store.readSyncTables { try $0.holds() }
    }

    package func decideSyncHold(_ hold: SyncHold, choice: SyncHoldChoice,
                                using authenticator: ManagementAuthenticator) throws {
        let itemID = hold.itemID, digest = hold.digest
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: SyncResolutionCopy.resolveReason)
        let key = try requireKey()
        let store = try store
        guard let open = try store.readSyncTables({ try $0.openHold(itemID: itemID, digest: digest) }) else {
            throw SyncResolutionError.notOpen
        }
        guard open.hold.token == hold.token else { throw SyncResolutionError.changed }
        guard open.hold.isReady else { throw SyncResolutionError.notReady }
        guard open.hold.choices.contains(choice) else { throw SyncResolutionError.choiceNotOffered }
        let content = try store.readSyncTables { try $0.holdRowContent(open, choice: choice) }
        var rows = SyncResolutionRows(allowRemote: syncCapture().allowRemote, now: currentDate)
        if let content {
            rows.other = try syncAppliedRecord(content, key: key)
            rows.otherName = content.name
        }
        try withSyncBackgroundChange(gate: .management) { store in
            try store.writeSyncTables { tables in
                guard let current = try tables.openHold(itemID: itemID, digest: digest) else {
                    throw SyncResolutionError.notOpen
                }
                guard current.hold == open.hold, try tables.holdRowContent(current, choice: choice) == content else {
                    throw SyncResolutionError.changed
                }
                switch open.hold.kind {
                case .credential:
                    let changed = choice == .keep ? try store.keepSyncHeld(tables, open.held, rows: rows)
                        : try store.discardSyncHeld(tables, open.held, rows: rows)
                    return ((), changed)
                case .branch:
                    return ((), try store.decideSyncHeldBranch(tables, open.held, choice: choice, rows: rows))
                }
            }
        }
    }
}

/// An undecided hold with its held version.
struct SyncOpenHold {
    let hold: SyncHold
    let held: SyncInboundItem
}

extension SyncTables {
    func holds() throws -> [SyncHold] {
        try heldRows(reason: .endedAdmission).compactMap { row in
            guard !row.arrival.decided else { return nil }
            return try hold(row)
        }
    }

    func openHold(itemID: SyncID, digest: SyncDigest) throws -> SyncOpenHold? {
        guard let row = try heldRow(itemID: itemID, digest: digest), row.reason == .endedAdmission,
              !row.arrival.decided, let hold = try hold(row) else { return nil }
        return SyncOpenHold(hold: hold, held: try row.item)
    }

    /// The content the decision writes into a credential row: the held content for a Keep, or the eligible
    /// fallback a withdrawn credential returns to for a Discard when no waiting change of content of its own
    /// shows in the row. Nil when the row keeps its content, goes to the Recycle Bin, or, for a branch, when the
    /// resolution needs no other row.
    func holdRowContent(_ open: SyncOpenHold, choice: SyncHoldChoice) throws -> BackupSnapshot.Credential? {
        let version = open.held.version
        if choice == .keep { return try Self.credential(of: version) }
        guard open.hold.kind == .credential, open.hold.isWithdrawn, try !hasWaitingContent(version.itemID),
              let record = try itemRecord(version.itemID), let fallback = try eligibleFallback(record) else { return nil }
        return try Self.credential(of: try fallback.version())
    }

    /// Whether this Mac's waiting send changes content: a pending revision or deletion, or a version built here.
    /// A waiting change of only the permission or recycle state carries the content Discard publishes instead.
    func hasWaitingContent(_ itemID: SyncID) throws -> Bool {
        if try builtVersion(itemID) != nil { return true }
        guard let intent = try pendingIntent(itemID)?.value else { return false }
        return intent.revision != nil || intent.action == .delete
    }

    /// The fallback a withdrawn credential returns to: its version from before, unless that one is held too.
    func eligibleFallback(_ record: SyncItemRecord) throws -> SyncStoredVersion? {
        guard let fallback = record.payload.fallback, try !isHeldFromEndedAdmission(try fallback.version()) else { return nil }
        return fallback
    }

    /// A version's credential object, validated as a reader validates it; nil for a deletion.
    static func credential(of version: SyncItemVersion) throws -> BackupSnapshot.Credential? {
        guard case .credential(let credential)? = try? SyncItemContent(version) else { return nil }
        return credential
    }

    private func hold(_ row: SyncHeldRow) throws -> SyncHold? {
        let version = try row.version
        let content = try? SyncItemContent(version)
        var name: String?
        if case .credential(let credential)? = content { name = credential.name }
        let keepable: Bool = content != nil && content != .newer
        let choices: [SyncHoldChoice] = keepable ? [.keep, .discard] : [.discard]
        let token = try holdToken(version)
        switch version.kind {
        case .group:
            return nil
        case .credential:
            let record = try itemRecord(version.itemID)
            let withdrawn: Bool = try record?.payload.applied?.version().digest == version.digest
            let waiting: Bool = try pendingIntent(version.itemID) != nil || builtVersion(version.itemID) != nil
            // A waiting change that a conflict on the original also meets has one branch already coming: Keep
            // would make a second, so only Discard is offered until that conflict is resolved.
            let conflicted: Bool = waiting && !(record?.payload.conflicts ?? []).isEmpty
            return SyncHold(itemID: version.itemID, digest: version.digest, kind: .credential, originID: nil,
                            credentialID: record?.credentialID, name: name, otherWriter: version.writerDevice,
                            isWithdrawn: withdrawn, hasWaitingSend: waiting, isReady: true,
                            choices: conflicted ? [.discard] : choices, token: token)
        case .branch:
            let origin = try version.originID.flatMap { try itemRecord($0) }
            var ready = false
            if let origin, origin.kind == .credential { ready = try ownVersion(origin) != nil }
            var waiting = false
            if let originID = version.originID {
                waiting = try pendingIntent(originID) != nil || builtVersion(originID) != nil
            }
            return SyncHold(itemID: version.itemID, digest: version.digest, kind: .branch, originID: version.originID,
                            credentialID: origin?.credentialID, name: name, otherWriter: version.writerDevice,
                            isWithdrawn: false, hasWaitingSend: waiting, isReady: ready, choices: choices,
                            token: token)
        }
    }
}

extension SyncTables {
    /// The hold's decision token: the held version, and this Mac's side of its record (a branch's original),
    /// with its newest and applied versions, pending intent and version built here.
    fileprivate func holdToken(_ version: SyncItemVersion) throws -> Data {
        var hasher = SHA256()
        hasher.update(data: version.digest.rawValue)
        let none = Data(count: SyncDigest.byteCount)
        if let side = version.kind == .branch ? version.originID : version.itemID {
            let record = try itemRecord(side)
            hasher.update(data: try record.flatMap { try ownVersion($0) }?.digest.rawValue ?? none)
            hasher.update(data: try record?.payload.applied?.version().digest.rawValue ?? none)
            if let pending = try pendingIntent(side)?.value { hasher.update(data: try SyncOutboundPayload(intent: pending).encoded()) }
            if let built = try builtVersion(side)?.value { hasher.update(data: built.bytes) }
        }
        return Data(hasher.finalize())
    }
}

extension VaultStore {
    /// Keep for a held credential version. Returns the credentials whose row changed.
    func keepSyncHeld(_ tables: SyncTables, _ held: SyncInboundItem, rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        let source = version.digest.rawValue
        var record = try tables.itemRecord(version.itemID) ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let base = try tables.coveringBase([version], record: record)
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .keep, covering: base)
        let kept = try SyncTables.credential(of: version)
        var waiting = try tables.takeWaitingSend(record)
        var folded: SyncIntent?
        if let change = waiting, change.revision == nil, change.action != .delete {
            folded = change
            waiting = nil
        }
        var changed: [String] = []
        var state = record.payload.permission
        if let kept, var row = rows.other {
            let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db)
            if let holder, holder.id != record.credentialID { throw VaultError.credentialNameConflict(kept.name) }
            let previous = try record.credentialID.flatMap {
                try CredentialRecord.fetchOne(tables.db, key: $0).map(authenticatedCredential)
            }
            var updated = state ?? SyncPermissionTable.initial(.arrival(remote: kept.permission), own: kept.permission,
                                                               allowRemote: rows.allowRemote)
            updated.applyVersion(permission: kept.permission, allowRemote: rows.allowRemote)
            updated.closeHold(source: source)
            updated.remove(.withdrawn, source: source)
            if previous == nil {
                for other in try tables.undecidedHolds(on: version.itemID) { updated.openHold(source: other) }
            }
            row.id = record.credentialID ?? UUID().uuidString
            row.permission = updated.effective.rawValue
            if row.deletedAt == nil, let recycled = folded?.recycledAt { row.deletedAt = recycled }
            try recycleClock(tables, &row, previous: previous, now: rows.now)
            if previous == nil {
                try credentialForPersistence(row).insert(tables.db)
            } else {
                try credentialForPersistence(row).update(tables.db)
            }
            record.credentialID = row.id
            record.payload.deleted = nil
            state = updated
            changed.append(row.id)
        } else if kept == nil {
            // A kept deletion: the credential goes to the Recycle Bin, as an applied tombstone moves it.
            record.payload.deleted = true
            if let id = record.credentialID, try recycleForDiscard(tables, credentialID: id, now: rows.now) {
                changed.append(id)
            }
            state?.closeHold(source: source)
            state?.remove(.withdrawn, source: source)
        }
        record.payload.permission = state
        try tables.save(record)
        if let id = record.credentialID, let state {
            _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = state }
            if !changed.contains(id) { changed.append(id) }
        }
        try tables.saveIntent(try keptIntent(record, kept: kept, base: base, folded: folded, state: state))
        if let waiting { try queueKeptBranch(tables, origin: record.itemID, waiting: waiting) }
        return changed
    }

    /// The kept version's intent: the held content unchanged, Hidden while a Hide intent is outstanding, with a
    /// folded change's stricter permission and recycle state; or a deletion.
    private func keptIntent(_ record: SyncItemRecord, kept: BackupSnapshot.Credential?, base: SyncVersionReference,
                            folded: SyncIntent?, state: SyncPermissionState?) throws -> SyncIntent {
        guard var object = kept else {
            return SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                              credentialID: record.credentialID, base: base, action: .delete)
        }
        let published = state?.publishing(object.permission) ?? object.permission
        object.permission = .strictest(published, [folded?.permission].compactMap { $0 })
        let recycledAt = folded?.recycledAt ?? object.deletedAt.map { sharedDateFormatter.string(from: $0) }
        object.deletedAt = try SyncTables.recycleTime(recycledAt)
        return SyncIntent(itemID: record.itemID.rawValue, kind: SyncItemKind.credential.rawValue,
                          credentialID: record.credentialID, base: base, action: .update,
                          revision: try SyncObjectCoding.encode(object), permission: object.permission,
                          recycledAt: recycledAt)
    }

    /// Queues the branch a Keep turns the waiting change into, under a new branch item.
    private func queueKeptBranch(_ tables: SyncTables, origin: SyncID, waiting: SyncIntent) throws {
        let branch = SyncID.random()
        try tables.save(SyncItemRecord(itemID: branch, kind: .branch))
        var change = waiting
        if change.action == .create { change.action = .update }
        try tables.saveHeldPlan(SyncHeldPlan(originID: origin.rawValue, branchID: branch.rawValue, waiting: change))
    }

    /// Discard for a held credential version. Returns the credentials whose row changed.
    func discardSyncHeld(_ tables: SyncTables, _ held: SyncInboundItem, rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        let source = version.digest.rawValue
        var record = try tables.itemRecord(version.itemID) ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
        let base = try tables.coveringBase([version], record: record)
        try tables.decideHeld(itemID: version.itemID, digest: version.digest, decision: .discard, covering: base)
        let withdrawn: Bool = try record.payload.applied?.version().digest == version.digest
        if withdrawn {
            // The withdrawn version is no longer this Mac's: its eligible fallback, if any, is again.
            record.payload.applied = try tables.eligibleFallback(record)
            record.payload.fallback = nil
            try tables.save(record)
        }
        let tombstone = try publishDiscard(tables, record: &record, base: base, own: try tables.ownContent(record))
        var changed: [String] = []
        var state = record.payload.permission
        state?.closeHold(source: source)
        state?.remove(.withdrawn, source: source)
        if let id = record.credentialID, try CredentialRecord.exists(tables.db, key: id) {
            if tombstone, try recycleForDiscard(tables, credentialID: id, now: rows.now) { changed.append(id) }
            // With no eligible version to return to, the discarded version's permission does not stay either.
            if tombstone, withdrawn { state?.applyRestriction(permission: .ask, allowRemote: rows.allowRemote) }
            if !tombstone, let content = try record.payload.applied.flatMap({ try SyncTables.credential(of: try $0.version()) }),
               var row = rows.other {
                if let holder = try CredentialRecord.filter(Column("name_index") == row.nameIndex).fetchOne(tables.db),
                   holder.id != id {
                    throw VaultError.credentialNameConflict(content.name)
                }
                let previous = try CredentialRecord.fetchOne(tables.db, key: id).map(authenticatedCredential)
                state?.applyVersion(permission: content.permission, allowRemote: rows.allowRemote)
                row.id = id
                row.permission = (state?.effective ?? content.permission).rawValue
                try recycleClock(tables, &row, previous: previous, now: rows.now)
                try credentialForPersistence(row).update(tables.db)
                changed.append(id)
            }
            if let state {
                record.payload.permission = state
                try tables.save(record)
                _ = try updateSyncPermission(tables.db, credentialID: id) { $0 = state }
                if !changed.contains(id) { changed.append(id) }
            }
        } else if let state {
            record.payload.permission = state
            try tables.save(record)
        }
        return changed
    }

    /// Keep or Discard for a held branch: resolved as Keep the Other's or Keep This Mac's against this Mac's
    /// version of the original, naming both digests, so the resolution, with the pointwise maximum and a fresh
    /// entry, covers the held branch. A branch made from a deletion, or one meeting a deletion here, maps to
    /// the delete-versus-edit choices. Returns the credentials whose row changed.
    func decideSyncHeldBranch(_ tables: SyncTables, _ held: SyncInboundItem, choice: SyncHoldChoice,
                              rows: SyncResolutionRows) throws -> [String] {
        let version = held.version
        guard let originID = version.originID, let origin = try tables.itemRecord(originID), origin.kind == .credential,
              let own = try tables.ownVersion(origin) else { throw SyncResolutionError.notReady }
        let base = SyncVersionReference(digest: version.digest, vector: try own.vector.merged(with: version.vector))
        try tables.decideHeld(itemID: version.itemID, digest: version.digest,
                              decision: choice == .keep ? .keep : .discard, covering: base)
        // The hold no longer limits the original, so the resolution sees only what else is open.
        if let id = origin.credentialID {
            _ = try updateSyncPermission(tables.db, credentialID: id) { $0.closeHold(source: version.digest.rawValue) }
        }
        guard let current = try tables.itemRecord(originID) else { throw SyncResolutionError.notOpen }
        let theirs = try SyncTables.credential(of: version)
        let mine = try tables.ownContent(current)
        let branch = try tables.itemRecord(version.itemID)
        let open: Bool = branch != nil && branch?.payload.closed != true
        let sides = SyncConflictSides(record: current, source: version.itemID.rawValue, other: SyncStoredVersion(held),
                                      otherVersion: version, theirs: theirs, mine: mine, mineVector: own.vector,
                                      branch: open ? version.itemID : nil, resolves: [own.digest, version.digest],
                                      isLocalOnly: false, isReady: true)
        let resolution: SyncResolutionChoice
        switch (choice, theirs != nil, mine != nil) {
        case (.keep, true, true): resolution = .keepTheOthers
        case (.keep, true, false): resolution = .keepTheEdit
        case (.discard, _, true): resolution = .keepThisMacs
        default: resolution = .acceptTheDeletion
        }
        var changed = try resolveSyncConflict(tables, sides, choice: resolution, rows: rows)
        if let id = origin.credentialID, !changed.contains(id) { changed.append(id) }
        return changed
    }
}
