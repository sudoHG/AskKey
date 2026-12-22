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
    /// The name the held version carries; nil for a deletion.
    package let name: String?
    /// The removed Mac that wrote it.
    package let otherWriter: DeviceID
    /// This Mac had applied it: its credential is withdrawn, Hidden, until the person decides.
    package let isWithdrawn: Bool
    /// A send of this Mac's waits with it: a pending change, or a version built here awaiting confirmation.
    package let hasWaitingSend: Bool
    /// False for a branch whose original this Mac holds no version of yet (#455 Fable R2-1) or has a conflict, a name
    /// collision or an unsent resolution of, and while another undecided hold is the applied version of the item, or
    /// of the branch's original: that one comes first.
    package let isReady: Bool
    /// Keep is offered only while the held content still validates and would not park a waiting change that
    /// cannot build, or make a second branch for one a conflict on the original already meets.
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
///   becomes a branch built after it; one of only the permission or recycle state folds into it and stays here.
/// - Credential, Discard: this Mac's newest eligible version, its waiting send if any, or a tombstone
///   (`HeldDiscard.swift`). A withdrawn credential returns to its eligible fallback, or to the Recycle Bin.
/// - Branch: Keep resolves as Keep the Other's, Discard as Keep This Mac's, through the resolution plans, whose
///   cleanup tombstone closes the held branch everywhere once the resolution is confirmed.
/// - Cleanup: Discard only, against the branch record.
extension Vault {
    package func syncHolds() throws -> [SyncHold] {
        try store.readSyncTables { try $0.holds() }
    }

    /// Decides `hold` as the person saw it. `renameSuffix` gives the suffix for a candidate number, as for a
    /// conflict's choices: a held branch kept as an edit of a credential deleted here becomes a new credential,
    /// under the first free `<name> <suffix>` while the deleted copy still holds its name.
    package func decideSyncHold(_ hold: SyncHold, choice: SyncHoldChoice, renameSuffix: (Int) -> String,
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
        let prepared = try store.readSyncTables { try $0.holdPreparation(open, choice: choice) }
        var rows = SyncResolutionRows(allowRemote: syncCapture().allowRemote, now: currentDate)
        if var content = prepared.content {
            if prepared.isNewItem, try isSyncNameTaken(content.name, key: key) {
                content.name = try freeSyncName(for: content.name, renameSuffix: renameSuffix, key: key)
            }
            rows.otherName = content.name
            rows.other = try syncAppliedRecord(content, key: key)
        }
        try withSyncBackgroundChange(gate: .management) { store in
            try store.writeSyncTables { tables in
                guard let current = try tables.openHold(itemID: itemID, digest: digest) else {
                    throw SyncResolutionError.notOpen
                }
                guard current.hold == open.hold, try tables.holdPreparation(current, choice: choice) == prepared else {
                    throw SyncResolutionError.changed
                }
                return ((), try store.decideSyncHold(tables, open, choice: choice, prepared: prepared, rows: rows))
            }
        }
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

    private func hold(_ row: SyncHeldRow) throws -> SyncHold? {
        let version = try row.version
        guard version.kind != .group, version.meaning != .newerContent else { return nil }
        let content = try? SyncItemContent(version)
        var name: String?
        if case .credential(let credential)? = content { name = credential.name }
        let side = version.kind == .branch ? version.originID : version.itemID
        let record = try side.flatMap { try itemRecord($0) }
        let waiting: Bool = try side.map { try pendingIntent($0) != nil || builtVersion($0) != nil } ?? false
        let behind = try isBehindWithdrawal(version)
        let token = try holdToken(version, record: record)
        if version.meaning == .cleanup {
            return SyncHold(itemID: version.itemID, digest: version.digest, kind: .cleanup, originID: version.originID,
                            credentialID: record?.credentialID, name: nil, otherWriter: version.writerDevice,
                            isWithdrawn: false, hasWaitingSend: waiting, isReady: !behind, choices: [.discard], token: token)
        }
        var keepable: Bool = content != nil
        if version.kind == .branch {
            // As for a branch that arrived: never over an unsent resolution, and after a conflict or a name collision on
            // the original.
            var ready = false
            if let record, record.kind == .credential {
                let unsent: Bool = try pendingIntent(record.itemID)?.value.resolves != nil
                let conflicted: Bool = try !(record.payload.conflicts ?? []).isEmpty || !collisions(on: record.itemID).isEmpty
                ready = try ownVersion(record) != nil && !unsent && !conflicted
            }
            return SyncHold(itemID: version.itemID, digest: version.digest, kind: .branch, originID: version.originID,
                            credentialID: record?.credentialID, name: name, otherWriter: version.writerDevice,
                            isWithdrawn: false, hasWaitingSend: waiting, isReady: ready && !behind,
                            choices: keepable ? [.keep, .discard] : [.discard], token: token)
        }
        let withdrawn: Bool = try record?.payload.applied?.version().digest == version.digest
        if waiting, let record {
            // A waiting change a conflict on the original also meets has one branch coming already, and one that
            // cannot build would be parked out of sight: Keep is not offered then, Discard is.
            let conflicted = !(record.payload.conflicts ?? []).isEmpty
            let builds = try waitingChangeBuilds(record)
            if conflicted || !builds { keepable = false }
        }
        return SyncHold(itemID: version.itemID, digest: version.digest, kind: .credential, originID: nil,
                        credentialID: record?.credentialID, name: name, otherWriter: version.writerDevice,
                        isWithdrawn: withdrawn, hasWaitingSend: waiting, isReady: !behind,
                        choices: keepable ? [.keep, .discard] : [.discard], token: token)
    }

    /// The hold's decision token: the held version, and this Mac's side of its record (a branch's original), with
    /// its newest and applied versions, pending intent and version built here.
    private func holdToken(_ version: SyncItemVersion, record: SyncItemRecord?) throws -> Data {
        var hasher = SHA256()
        hasher.update(data: version.digest.rawValue)
        let none = Data(count: SyncDigest.byteCount)
        if let record {
            hasher.update(data: try ownVersion(record)?.digest.rawValue ?? none)
            hasher.update(data: try record.payload.applied?.version().digest.rawValue ?? none)
            if let pending = try pendingIntent(record.itemID)?.value {
                hasher.update(data: try SyncOutboundPayload(intent: pending).encoded())
            }
            if let built = try builtVersion(record.itemID)?.value { hasher.update(data: built.bytes) }
        }
        return Data(hasher.finalize())
    }
}
