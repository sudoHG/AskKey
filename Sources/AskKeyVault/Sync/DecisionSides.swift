import AskKeyDevices
import CryptoKit
import Foundation

/// The two sides of a conflict or of a held change, as the person compares them before they choose (credential-sync spec →
/// Conflicts, collisions and holds). Each is as its choice would publish it, so its permission is Hidden while a Hide of
/// the person's is outstanding.
package struct SyncDecisionSides: Equatable, Sendable {
    /// This Mac's side; nil for a deletion. For a held change it is what Discard publishes. It is nil as well for a held
    /// branch whose original this Mac has no version of: nothing is here then, and `SyncHold.discardDeletes` is false.
    package let thisMac: ManagedTextCredential?
    /// The other Mac's side; nil for a deletion. It has no row here, so its `id` is empty.
    package let other: ManagedTextCredential?
    /// What differs, empty if nothing does; nil when either side is no credential, since there is nothing to compare.
    package let differences: [SyncDifference]?

    fileprivate init(_ sides: SyncComparedSides, includeSecrets: Bool) {
        thisMac = sides.mine.map { ManagedTextCredential($0, id: sides.credentialID, includeSecrets: includeSecrets) }
        other = sides.theirs.map { ManagedTextCredential($0, id: "", includeSecrets: includeSecrets) }
        differences = sides.mine.flatMap { mine in sides.theirs.map { SyncDifference.between(mine, $0) } }
    }
}

/// One thing in which two sides differ. Of the private notes and of a component's content it says no more than that,
/// because the App shows neither before a reveal.
package enum SyncDifference: Hashable, Sendable {
    /// One text or file against several components, or a text against a file.
    case payloadKind
    case name, group, permission, expiry, isRecycled, usageInstructions, privateNotes
    /// How a component is delivered; its name is nil for a credential of a single text or file.
    case mapping(component: String?)
    /// A component's value, its file name or its masking.
    case content(component: String?)
    /// Only one side has the component.
    case component(String?)

    static func between(_ mine: BackupSnapshot.Credential, _ theirs: BackupSnapshot.Credential) -> [SyncDifference] {
        var found: [SyncDifference] = []
        func compare<T: Equatable>(_ field: KeyPath<BackupSnapshot.Credential, T>, _ difference: SyncDifference) {
            if mine[keyPath: field] != theirs[keyPath: field] { found.append(difference) }
        }
        compare(\.name, .name)
        compare(\.groupName, .group)
        compare(\.permission, .permission)
        compare(\.expiresAt, .expiry)
        if (mine.deletedAt == nil) != (theirs.deletedAt == nil) { found.append(.isRecycled) }
        compare(\.payloadKind, .payloadKind)
        compare(\.usageInstructions, .usageInstructions)
        compare(\.privateNotes, .privateNotes)
        // The name that a single text or file has as a component comes from its mapping, and nobody sees it.
        func named(_ side: BackupSnapshot.Credential) -> [(name: String?, component: CredentialComponentInput)] {
            side.components.map { (side.payloadKind == .bundle ? $0.name : nil, $0) }
        }
        let ours = named(mine), others = named(theirs)
        for (name, component) in ours {
            guard let other = others.first(where: { $0.name == name })?.component else {
                found.append(.component(name))
                continue
            }
            if component.delivery != other.delivery { found.append(.mapping(component: name)) }
            if component.value != other.value || component.masked != other.masked { found.append(.content(component: name)) }
        }
        for (name, _) in others where !ours.contains(where: { $0.name == name }) { found.append(.component(name)) }
        return found
    }
}

/// Both sides as their choices publish them, still with their secrets.
private struct SyncComparedSides {
    let mine: BackupSnapshot.Credential?
    let theirs: BackupSnapshot.Credential?
    /// Empty when this Mac has no credential of the item.
    let credentialID: String
}

/// Each read takes a decision as its list gave it, in the management session. It throws `changed` if a side has changed
/// since, `notOpen` if there is nothing to decide any more, and `notReady` while the held version that stands here comes
/// first, because that decides what this Mac's side is. The first form says nothing that a credential's page keeps back
/// before a reveal; `revealSyncSides` returns everything, after one system authentication for both sides.
extension Vault {
    package func syncSides(of conflict: SyncConflict) throws -> SyncDecisionSides {
        try requireManagementSession()
        return SyncDecisionSides(try comparedSides(of: conflict), includeSecrets: false)
    }

    package func revealSyncSides(of conflict: SyncConflict, using authenticator: ManagementAuthenticator) throws -> SyncDecisionSides {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.revealReason)
        return SyncDecisionSides(try comparedSides(of: conflict), includeSecrets: true)
    }

    /// Nil for a held cleanup, which has no sides.
    package func syncSides(of hold: SyncHold) throws -> SyncDecisionSides? {
        try requireManagementSession()
        return try comparedSides(of: hold).map { SyncDecisionSides($0, includeSecrets: false) }
    }

    package func revealSyncSides(of hold: SyncHold, using authenticator: ManagementAuthenticator) throws -> SyncDecisionSides? {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: CredentialManagementCopy.revealReason)
        return try comparedSides(of: hold).map { SyncDecisionSides($0, includeSecrets: true) }
    }

    private func comparedSides(of conflict: SyncConflict) throws -> SyncComparedSides {
        _ = try requireKey()
        // It takes the device lock, so it is read before the transaction.
        let allowRemote = syncCapture().allowRemote
        let store = try store
        return try store.readSyncTables { tables in
            guard let sides = try tables.conflictSides(itemID: conflict.itemID, source: conflict.source) else {
                throw SyncResolutionError.notOpen
            }
            guard sides.token == conflict.token else { throw SyncResolutionError.changed }
            guard try tables.withdrawalWait(on: sides.record) == nil else { throw SyncResolutionError.notReady }
            let state = sides.record.payload.permission
            var mine = sides.mine
            // A credential bound here with no known version, whose content only its row has until a build.
            if mine == nil, sides.mineDeleted == false {
                mine = try store.syncRowContent(tables, sides.record)
                if let state { mine?.permission = state.synced }
            }
            // One that is shown here alone can still be edited, without a library too, where only its row has the edit.
            if sides.isLocalOnly, let waiting = mine, var row = try store.syncRowContent(tables, sides.record) {
                (row.permission, row.expiresAt, row.deletedAt) = (waiting.permission, waiting.expiresAt, waiting.deletedAt)
                mine = row
            }
            // A side that no other Mac holds stays as it waits, with the permission it already has.
            let staysUnsent = sides.isReady && sides.resolves == nil
            mine = staysUnsent ? mine?.taken(state) : mine?.keptHere(state, allowRemote: allowRemote)
            return SyncComparedSides(mine: mine, theirs: sides.theirs?.taken(state), credentialID: sides.record.credentialID ?? "")
        }
    }

    private func comparedSides(of hold: SyncHold) throws -> SyncComparedSides? {
        _ = try requireKey()
        let allowRemote = syncCapture().allowRemote
        let store = try store
        return try store.readSyncTables { tables in
            guard let open = try store.openSyncHold(tables, itemID: hold.itemID, digest: hold.digest) else {
                throw SyncResolutionError.notOpen
            }
            guard open.hold.token == hold.token else { throw SyncResolutionError.changed }
            guard open.hold.kind != .cleanup else { return nil }
            guard try !tables.isBehindWithdrawal(open.held.version) else { throw SyncResolutionError.notReady }
            let version = open.held.version
            let record = try (version.kind == .branch ? version.originID : version.itemID).flatMap { try tables.itemRecord($0) }
                ?? SyncItemRecord(itemID: version.itemID, kind: .credential)
            let state = record.payload.permission
            // One that a reader would refuse is only shown, and Keep is not offered for it.
            var theirs = version.contentFormat == SyncItemVersion.contentFormat
                ? try SyncObjectCoding.storedCredential(version.content) : nil
            if open.hold.kind == .branch {
                theirs = theirs?.taken(state)
            } else {
                let change = try tables.waitingSend(record).flatMap { tables.foldedChange($0, keeping: version.digest) }
                theirs = try theirs?.keptHeld(folding: change, state)
            }
            return SyncComparedSides(mine: try store.syncDiscardSide(tables, of: version, on: record, allowRemote: allowRemote),
                                     theirs: theirs, credentialID: record.credentialID ?? "")
        }
    }
}

private extension ManagedTextCredential {
    /// A side as the credential's page has it (`Vault.managedCredential`), which nothing here has a row for.
    init(_ side: BackupSnapshot.Credential, id: String, includeSecrets: Bool) {
        let single = side.payloadKind == .bundle ? nil : side.components.first
        var value: String?, filename: String?, bytes: Data?
        switch single?.value {
        case .text(let text): value = text
        case .file(let name, let content): (filename, bytes) = (name, content)
        case nil: break
        }
        self.init(
            id: id, name: side.name, value: includeSecrets ? value : nil, usageInstructions: side.usageInstructions,
            privateNotes: includeSecrets ? side.privateNotes : nil, groupName: side.groupName,
            environmentVariable: single?.delivery.environmentVariable, permission: side.permission, expiresAt: side.expiresAt,
            payloadKind: side.payloadKind, originalFilename: includeSecrets ? filename : nil, byteSize: bytes?.count,
            contentDigest: bytes.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
            fileBytes: includeSecrets ? bytes : nil,
            components: side.payloadKind != .bundle ? [] : side.components.map {
                // Masking is part of the content, so it stays back with the value.
                ManagedCredentialComponent(name: $0.name, kind: $0.value.payloadKind, value: includeSecrets ? $0.value : nil,
                                           delivery: $0.delivery, masked: includeSecrets ? $0.masked : true)
            },
            deletedAt: side.deletedAt)
    }
}
