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
/// has no prompt: its Discard is automatic (`HeldBuild.swift`). A version in a newer content format is not
/// listed: nothing decides it before a reader understands it.
package struct SyncHold: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case credential
        case branch
        /// A branch's cleanup tombstone: only Discard, which keeps the branch as it is here and never deletes the
        /// original (Astra R1-1).
        case cleanup
    }

    /// The held version's record: the credential's item, or the branch's.
    package let itemID: SyncID
    package let digest: SyncDigest
    package let kind: Kind
    /// A branch's original.
    package let originID: SyncID?
    /// This Mac's credential of the item, or of the branch's original.
    package let credentialID: String?
    /// What the credential is called: in the held version, or, for a deletion or a cleanup, here.
    package let name: String?
    /// The held version deletes the credential, or is the cleanup of a branch.
    package let isDeletion: Bool
    /// The Mac that wrote it, by its device and by its admission.
    package let otherWriter: DeviceID
    package let writerAdmission: SyncDigest
    /// What that Mac is called; nil if this Mac never read it.
    package let macName: String?
    /// A Remove ended that Mac's membership. It is false for a Mac that left, and for one that wrote on a branch that this
    /// Mac left at a fork, which may still be a member.
    package let wasRemoved: Bool
    /// This Mac had applied it: its credential is withdrawn, Hidden, until the person decides.
    package let isWithdrawn: Bool
    /// A send of this Mac's waits with it: a pending change, or a version built here awaiting confirmation.
    package let hasWaitingSend: Bool
    /// Set for a branch whose original this Mac holds no version of yet (#455 Fable R2-1) or has a conflict, a name
    /// collision or an unsent resolution of, and while another undecided hold is the applied version of the item, or
    /// of the branch's original: that one comes first. Without a library no resolution is sent any more, so none waits for
    /// that.
    package let waitsFor: SyncDecisionWait?
    package var isReady: Bool { waitsFor == nil }
    /// Keep is offered only while the held content still validates and would not park a waiting change that
    /// cannot build, or make a second branch for one a conflict on the original already meets. Without a library no waiting
    /// change of content builds, and a branch whose original this Mac never had can only be closed.
    package let choices: [SyncHoldChoice]
    /// Discard deletes the credential, on every Mac: this Mac has no version of its own that counts, or has deleted it. False
    /// while the version that stands here comes first, which decides that too.
    package let discardDeletes: Bool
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
///   becomes a branch built after it; one of only the permission or recycle state folds into it and stays here.
/// - Credential, Discard: this Mac's newest eligible version, its waiting send if any, or a tombstone
///   (`HeldDiscard.swift`). A withdrawn credential returns to its eligible fallback, or to the Recycle Bin.
/// - Branch: Keep resolves as Keep the Other's, Discard as Keep This Mac's, through the resolution plans, whose
///   cleanup tombstone closes the held branch everywhere once the resolution is confirmed.
/// - Cleanup: Discard only, against the branch record.
extension Vault {
    package func syncHolds() throws -> SyncDecisionList<SyncHold> {
        let store = try store
        return try store.readSyncTables { try store.syncHolds($0) }
    }

    /// One authentication for the checked changes. Compare all of them in one read before writing any.
    package func decideSyncHolds(_ holds: [SyncHold], choice: SyncHoldChoice, renameSuffix: (SyncHold, Int) -> String,
                                 using authenticator: ManagementAuthenticator) throws {
        let session = try authorizeSyncSession(using: authenticator, reason: SyncResolutionCopy.resolveReason)
        let key = try requireKey()
        let store = try store
        let checked = try store.readSyncTables { tables in
            let steps = try holds.compactMap { hold -> SyncHoldStep? in
                guard let open = try store.openSyncHold(tables, itemID: hold.itemID, digest: hold.digest) else { return nil }
                guard open.hold.token == hold.token else { throw SyncResolutionError.changed }
                return SyncHoldStep(hold: open.hold, vector: open.held.version.vector)
            }
            // The order of the list, in which what is not checked has its place too.
            return SyncHoldStep.grouped(steps, in: steps.count > 1 ? try store.syncHolds(tables).elements : [])
        }
        guard !checked.isEmpty else { throw SyncResolutionError.notOpen }
        var taken: VaultError?, refused: SyncResolutionError?, isDecided = false
        for group in checked {
            var remaining = group[...]
            var kept: [SyncHoldStep] = []
            while let step = remaining.popFirst() {
                guard managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
                let hold = step.hold
                let action = hold.kind == .cleanup ? SyncHoldChoice.discard : choice
                guard hold.isReady, step.offered.contains(action), hold.choices.contains(action) else { continue }
                let covering = kept.first { $0.dominates(step) }
                do {
                    remaining = try decide(hold, choice: action, coveredBy: covering, following: remaining,
                                           renameSuffix: { renameSuffix(hold, $0) }, key: key, session: session)
                    if action == .keep, hold.kind == .credential, covering == nil { kept.append(step) }
                    isDecided = true
                } catch VaultError.credentialNameConflict(let name) {
                    taken = taken ?? .credentialNameConflict(name)
                } catch let error as SyncResolutionError {
                    // A change since the initial read affects only this decision.
                    refused = refused ?? error
                }
            }
        }
        if let taken { throw taken }
        if let refused, !isDecided { throw refused }
    }

    /// Decide one hold and return what remains of the selection on this credential.
    private func decide(_ hold: SyncHold, choice: SyncHoldChoice, coveredBy covering: SyncHoldStep?,
                        following: ArraySlice<SyncHoldStep>, renameSuffix: (Int) -> String, key: SymmetricKey,
                        session: UInt64) throws -> ArraySlice<SyncHoldStep> {
        let store = try store
        let prepared = try store.readSyncTables { tables in
            guard let open = try store.openSyncHold(tables, itemID: hold.itemID, digest: hold.digest),
                  open.hold == hold else { throw SyncResolutionError.changed }
            return try tables.holdPreparation(open, choice: choice)
        }
        var rows = SyncResolutionRows(allowRemote: syncCapture().allowRemote, now: currentDate)
        if covering == nil, var content = prepared.content {
            if prepared.isNewItem, try isSyncNameTaken(content.name, key: key) {
                content.name = try freeSyncName(for: content.name, renameSuffix: renameSuffix, key: key)
            }
            rows.otherName = content.name
            rows.other = try syncAppliedRecord(content, key: key)
        }
        return try withSyncBackgroundChange(gate: .management) { store in
            guard managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
            return try store.writeSyncTables { tables in
                guard let current = try store.openSyncHold(tables, itemID: hold.itemID, digest: hold.digest),
                      current.hold == hold, try tables.holdPreparation(current, choice: choice) == prepared else {
                    throw SyncResolutionError.changed
                }
                let changed: [String]
                if let covering {
                    let base = SyncVersionReference(digest: covering.hold.digest, vector: covering.vector)
                    changed = try store.closeCoveredSyncHold(tables, hold, by: base)
                } else {
                    changed = try store.decideSyncHold(tables, current, choice: choice, prepared: prepared, rows: rows)
                }
                // Read our own changes before another writer can intervene. A branch needs the original as shown.
                let next = try following.compactMap { step -> SyncHoldStep? in
                    let later = step.hold
                    guard later.kind != .branch || hold.kind == .cleanup,
                          let open = try store.openSyncHold(tables, itemID: later.itemID, digest: later.digest) else { return nil }
                    return SyncHoldStep(hold: open.hold, vector: step.vector, offered: step.offered)
                }
                return (next[...], changed)
            }
        }
    }
}

/// Keep the vectors for ordering, without keeping the credentials' contents.
private struct SyncHoldStep: Equatable, Sendable {
    let hold: SyncHold
    let vector: SyncVersionVector
    /// The choices when the person looked at it. What an earlier decision makes possible is not theirs yet.
    let offered: [SyncHoldChoice]

    init(hold: SyncHold, vector: SyncVersionVector, offered: [SyncHoldChoice]? = nil) {
        (self.hold, self.vector, self.offered) = (hold, vector, offered ?? hold.choices)
    }

    /// By credential, and those of one as they stand in `list`.
    static func grouped(_ steps: [Self], in list: [SyncHold]) -> [[Self]] {
        let places = Dictionary(list.enumerated().map { ($1.digest, $0) }, uniquingKeysWith: min)
        return grouped(steps).map { group in
            group.sorted { places[$0.hold.digest, default: .max] < places[$1.hold.digest, default: .max] }
        }
    }

    private static func grouped(_ steps: [Self]) -> [[Self]] {
        var groups = Dictionary(grouping: steps) { $0.hold.originID ?? $0.hold.itemID }
        return steps.compactMap { groups.removeValue(forKey: $0.hold.originID ?? $0.hold.itemID) }
    }

    static func ordered(_ steps: [Self]) -> [[Self]] {
        grouped(steps).map { group in
            guard group.count > 1 else { return group }
            // Dominance is a partial order. Take the lowest digest with no older version left.
            let sorted = group.sorted {
                if $0.hold.isWithdrawn != $1.hold.isWithdrawn { return $0.hold.isWithdrawn }
                if ($0.hold.kind == .credential) != ($1.hold.kind == .credential) { return $0.hold.kind == .credential }
                return $0.hold.digest < $1.hold.digest
            }
            var older = sorted.map { step in
                step.hold.isWithdrawn ? 0 : sorted.count { step.dominates($0) }
            }
            var result: [Self] = []
            while let first = older.firstIndex(of: 0) {
                result.append(sorted[first])
                older[first] = -1
                for index in sorted.indices where older[index] > 0 && sorted[index].dominates(sorted[first]) {
                    older[index] -= 1
                }
            }
            return result
        }
    }

    func dominates(_ other: Self) -> Bool {
        hold.itemID == other.hold.itemID && vector.compare(other.vector) == .dominates
    }
}

/// An undecided hold with its held version.
struct SyncOpenHold {
    let hold: SyncHold
    let held: SyncInboundItem
}

/// What a decision writes, read before its transaction and read again inside it: the content the credential row
/// takes (the held content for a Keep, a held branch's for Keep the Other's or Keep the Edit, or the eligible
/// fallback a withdrawn credential returns to), the conflict choice a branch decision maps to, and whether the
/// content becomes a new credential, which needs a free name.
struct SyncHoldPreparation: Equatable {
    var content: BackupSnapshot.Credential?
    var resolution: SyncResolutionChoice?
    var isNewItem = false
}

extension VaultStore {
    func syncHolds(_ tables: SyncTables) throws -> SyncDecisionList<SyncHold> {
        let macs = try tables.memberList()
        var holds = SyncDecisionList<SyncHoldStep>(missingCount: try tables.unreadableHeldCount(reason: .endedAdmission))
        for row in try tables.heldRows(reason: .endedAdmission) where !row.arrival.decided {
            try holds.add(tables) {
                let version = try row.version
                guard let hold = try syncHold(tables, version, macs) else { return nil }
                return SyncHoldStep(hold: hold, vector: version.vector)
            }
        }
        return SyncDecisionList(SyncHoldStep.ordered(holds.elements).flatMap { $0.map(\.hold) }, missingCount: holds.missingCount)
    }

    func openSyncHold(_ tables: SyncTables, itemID: SyncID, digest: SyncDigest) throws -> SyncOpenHold? {
        guard let row = try tables.heldRow(itemID: itemID, digest: digest), row.reason == .endedAdmission,
              !row.arrival.decided else { return nil }
        let item = try row.item
        guard let hold = try syncHold(tables, item.version, tables.memberList()) else { return nil }
        return SyncOpenHold(hold: hold, held: item)
    }
}

extension SyncTables {
    func holdPreparation(_ open: SyncOpenHold, choice: SyncHoldChoice) throws -> SyncHoldPreparation {
        let version = open.held.version
        switch open.hold.kind {
        case .cleanup:
            return SyncHoldPreparation()
        case .credential:
            if choice == .keep { return SyncHoldPreparation(content: try Self.credential(of: version)) }
            guard open.hold.isWithdrawn, let record = try itemRecord(version.itemID), try !hasWaitingContent(record),
                  try !waitsWithKeptContent(record), let fallback = try eligibleFallback(record) else {
                return SyncHoldPreparation()
            }
            return SyncHoldPreparation(content: try Self.credential(of: try fallback.version()))
        case .branch:
            let theirs = try Self.credential(of: version)
            let mine = try version.originID.flatMap { try itemRecord($0) }.flatMap { try ownContent($0) }
            let resolution: SyncResolutionChoice
            switch (choice, theirs != nil, mine != nil) {
            case (.keep, true, true): resolution = .keepTheOthers
            case (.keep, true, false): resolution = .keepTheEdit
            case (.discard, _, true): resolution = .keepThisMacs
            default: resolution = .acceptTheDeletion
            }
            let takesTheirs: Bool = resolution == .keepTheOthers || resolution == .keepTheEdit
            return SyncHoldPreparation(content: takesTheirs ? theirs : nil, resolution: resolution,
                                       isNewItem: resolution == .keepTheEdit)
        }
    }

    /// A version's credential object, validated as a reader validates it; nil for a deletion.
    static func credential(of version: SyncItemVersion) throws -> BackupSnapshot.Credential? {
        guard case .credential(let credential)? = try? SyncItemContent(version) else { return nil }
        return credential
    }

    /// The hold's decision token: the held version, and this Mac's side of its record (a branch's original), with
    /// its newest and applied versions, the eligible fallback, its permission, pending intent and version built here. So
    /// where Discard leads is part of it: a later departure can take the fallback away, and Discard is a deletion then.
    /// What can be chosen is too: a conflict that goes makes Keep possible, and changes nothing else here.
    fileprivate func holdToken(_ version: SyncItemVersion, record: SyncItemRecord?, discardDeletes: Bool, isKeepable: Bool,
                               isReady: Bool) throws -> Data {
        var hasher = SHA256()
        hasher.update(data: version.digest.rawValue)
        hasher.update(data: Data([discardDeletes, isKeepable, isReady].map { $0 ? 1 : 0 }))
        let none = Data(count: SyncDigest.byteCount)
        if let record {
            hasher.update(data: try ownVersion(record)?.digest.rawValue ?? none)
            hasher.update(data: try record.payload.applied?.version().digest.rawValue ?? none)
            hasher.update(data: try eligibleFallback(record)?.version().digest.rawValue ?? none)
            hasher.update(data: record.payload.permission?.shownMark ?? Data())
            if let pending = try pendingIntent(record.itemID)?.value {
                hasher.update(data: try SyncOutboundPayload(intent: pending).encoded())
            }
            if let built = try builtVersion(record.itemID)?.value { hasher.update(data: built.bytes) }
        }
        return Data(hasher.finalize())
    }
}

extension VaultStore {
    private func syncHold(_ tables: SyncTables, _ version: SyncItemVersion, _ macs: SyncMemberList) throws -> SyncHold? {
        guard version.kind != .group, version.meaning != .newerContent else { return nil }
        let content = try? SyncItemContent(version)
        let kind: SyncHold.Kind = version.meaning == .cleanup ? .cleanup : version.kind == .branch ? .branch : .credential
        let record = try (version.kind == .branch ? version.originID : version.itemID).flatMap { try tables.itemRecord($0) }
        let pending = try record.flatMap { try tables.pendingIntent($0.itemID)?.value }
        let isWaiting: Bool = try pending != nil || record.map { try tables.builtVersion($0.itemID) != nil } ?? false
        let hasLibrary = try tables.isBound()
        var isKeepable = content != nil
        let withdrawal = try tables.isBehindWithdrawal(version) ? record.flatMap { try tables.withdrawalWait(on: $0) } : nil
        var wait = withdrawal
        // Whether this Mac has a side for Discard to publish, be it a deletion.
        var hasSide = kind == .credential
        switch kind {
        case .cleanup: isKeepable = false
        case .branch:
            // As for a branch that arrived: never over an unsent resolution, and after a conflict or a name collision on
            // the original.
            if let record, record.kind == .credential, try tables.branchCounterpart(of: record) != nil {
                hasSide = true
                let isConflicted = !(record.payload.conflicts ?? []).isEmpty, isUnsent = hasLibrary && pending?.resolves != nil
                if wait == nil, try isConflicted || isUnsent || !tables.collisions(on: record.itemID).isEmpty {
                    wait = try tables.decisionWait(on: record, besidesConflict: isConflicted)
                }
            } else if hasLibrary {
                // A deletion of this Mac's own that is not sent yet stands for the original, once it is.
                wait = wait ?? (pending == nil ? .original : .send)
            } else {
                isKeepable = false
            }
        case .credential:
            if isWaiting, let record {
                // A waiting change a conflict on the original also meets has one branch coming already, and one that
                // cannot build would be parked out of sight: Keep is not offered then, Discard is. An earlier decision
                // that waits becomes no branch, since the next Keep folds it in.
                let builds = try tables.waitingChangeBuilds(record) && (hasLibrary || !tables.hasWaitingContent(record))
                let isChange = try tables.waitingSend(record)?.decision == nil
                if !builds || isChange && !(record.payload.conflicts ?? []).isEmpty { isKeepable = false }
            }
        }
        var name: String?
        if case .credential(let credential)? = content { name = credential.name }
        let discardDeletes = try hasSide && withdrawal == nil && deletesOnDiscard(tables, version, record)
        return SyncHold(
            itemID: version.itemID, digest: version.digest, kind: kind, originID: version.originID,
            credentialID: record?.credentialID, name: try name ?? syncName(tables, record),
            isDeletion: version.contentFormat == SyncItemVersion.tombstoneFormat, otherWriter: version.writerDevice,
            writerAdmission: version.writerAdmission, macName: macs.name(of: version.writerAdmission),
            wasRemoved: try tables.wasRemoved(version.writerAdmission),
            isWithdrawn: try kind == .credential && record?.payload.applied?.version().digest == version.digest,
            hasWaitingSend: isWaiting, waitsFor: wait, choices: isKeepable ? [.keep, .discard] : [.discard],
            discardDeletes: discardDeletes,
            token: try tables.holdToken(version, record: record, discardDeletes: discardDeletes, isKeepable: isKeepable,
                                        isReady: wait == nil))
    }

    private func deletesOnDiscard(_ tables: SyncTables, _ held: SyncItemVersion, _ record: SyncItemRecord?) throws -> Bool {
        let record = record ?? SyncItemRecord(itemID: held.itemID, kind: .credential)
        do {
            return try syncDiscardSide(tables, of: held, on: record, allowRemote: false) == nil
        } catch let refused as SyncStorageError {
            throw refused
        } catch {
            // The content is the one of the credential's row, and that does not open: it is there, whatever it says.
            return false
        }
    }
}
