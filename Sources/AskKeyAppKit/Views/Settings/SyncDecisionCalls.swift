import AskKeyDevices
import AskKeyVault
import Foundation

/// What the model of the decisions calls, so that every screen can be drawn without a Vault. Each runs off the main thread,
/// because a pass of sync may hold the database.
struct SyncDecisionCalls {
    var list: () throws -> SyncDecisions
    /// What the two sides are, without contents, file names, masking or private notes.
    var conflictSides: (SyncConflict) throws -> SyncSides
    /// Nil for the cleanup of a branch, which has none.
    var heldSides: (SyncHold) throws -> SyncSides?
    var revealConflict: (SyncConflict, ManagementAuthenticator) throws -> SyncSides
    var revealHeld: (SyncHold, ManagementAuthenticator) throws -> SyncSides?
    var freeName: (SyncCollision) throws -> String
    var resolve: (SyncConflict, SyncResolutionChoice, ManagementAuthenticator) throws -> Void
    var rename: (SyncCollision, String, ManagementAuthenticator) throws -> Void
    var decide: ([SyncHold], SyncHoldChoice, ManagementAuthenticator) throws -> Void
    var markRevoked: (SyncDigest, [SyncExposureEntry]) throws -> Void
    /// As long as a second click may still follow the first.
    var waitForSecondClick: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(500)) }
    /// The records of sync that did not open.
    var ignoreSetAside: (ManagementAuthenticator) throws -> Void
    /// These run on the main thread, where the coordinator is.
    var fork = SyncChooserModel.Calls.none

    /// A library that never synced, for views without a Vault.
    static let none = SyncDecisionCalls(
        list: { SyncDecisions() }, conflictSides: { _ in throw SyncResolutionError.notOpen },
        heldSides: { _ in throw SyncResolutionError.notOpen }, revealConflict: { _, _ in throw SyncResolutionError.notOpen },
        revealHeld: { _, _ in throw SyncResolutionError.notOpen }, freeName: { _ in throw SyncResolutionError.notOpen },
        resolve: { _, _, _ in throw SyncResolutionError.notOpen }, rename: { _, _, _ in throw SyncResolutionError.notOpen },
        decide: { _, _, _ in throw SyncResolutionError.notOpen }, markRevoked: { _, _ in throw SyncResolutionError.notOpen },
        ignoreSetAside: { _ in throw SyncResolutionError.notOpen })

    static let live = Self.vault(.shared, fork: .live)

    static func vault(_ vault: Vault, fork: SyncChooserModel.Calls = .none) -> Self {
        SyncDecisionCalls(
            list: {
                let exposures = try vault.syncCredentialsToChange()
                return SyncDecisions(
                    isInLibrary: try vault.syncBinding()?.isMember == true, holds: try vault.syncHolds().elements,
                    collisions: try vault.syncCollisions().elements, conflicts: try vault.syncConflicts().elements,
                    recycled: Dictionary(uniqueKeysWithValues: try vault.syncRecycledCredentials().map { ($0.credentialID, $0) }),
                    exposures: exposures.elements, hasUnreadableExposure: exposures.missingCount > 0)
            },
            conflictSides: { SyncSides(try vault.syncSides(of: $0)) },
            heldSides: { try vault.syncSides(of: $0).map(SyncSides.init) },
            revealConflict: { SyncSides(try vault.revealSyncSides(of: $0, using: $1)) },
            revealHeld: { try vault.revealSyncSides(of: $0, using: $1).map(SyncSides.init) },
            freeName: { try vault.freeSyncName(for: $0.name, renameSuffix: SyncDecisionText.renameSuffix(mac: $0.macName)) },
            resolve: { conflict, choice, authenticator in
                try vault.resolveSyncConflict(conflict, choice: choice, renameSuffix: SyncDecisionText.renameSuffix(mac: conflict.macName),
                                              using: authenticator)
            },
            rename: { collision, name, authenticator in
                try vault.resolveSyncCollision(itemID: collision.itemID, digest: collision.digest, choice: .rename(name),
                                               renameSuffix: SyncDecisionText.renameSuffix(mac: collision.macName), using: authenticator)
            },
            decide: { holds, choice, authenticator in
                try vault.decideSyncHolds(holds, choice: choice,
                                          renameSuffix: { hold, number in
                                              SyncDecisionText.renameSuffix(mac: hold.macName)(number)
                                          }, using: authenticator)
            },
            markRevoked: { try vault.markSyncExposuresRevoked(admission: $0, $1) },
            ignoreSetAside: { try vault.ignoreSyncSetAsideRecords(using: $0) }, fork: fork)
    }
}

extension SyncSides {
    init(_ sides: SyncDecisionSides) {
        self.init(thisMac: sides.thisMac, other: sides.other, differences: Set(sides.differences ?? []))
    }
}
