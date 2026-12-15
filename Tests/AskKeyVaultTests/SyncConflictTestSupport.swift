import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Conflicts between this Mac ("Here") and B on a member library, for the conflict and resolution tests.
/// Synthetic values only.
class SyncConflictTestCase: SyncOutboundTestCase {
    /// B's credential `name` applied here at {B: 1}, edited here, then B's concurrent edit at {B: 2}: a conflict
    /// on the original whose own side is this Mac's pending intent.
    func conflictOnTheOriginal(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String,
                               theirs: CredentialPermission = .ask, file: StaticString = #filePath,
                               line: UInt = #line) throws -> (remote: SyncInboundItem, other: SyncInboundItem, id: String) {
        let (remote, id) = try remoteCredential(library, macs, name)
        _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: "synthetic-local"), using: .allow)
        let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            name, value: "synthetic-b", permission: theirs))
        XCTAssertEqual(try receive(library, macs, other), [.conflict], file: file, line: line)
        return (remote, other, id)
    }

    /// A second Mac's library, applying what the same software Macs sign.
    func secondMac(_ library: SyncPermissionLibrary) throws -> SyncPermissionLibrary {
        let other = try makeLibrary()
        try other.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
        return other
    }

    @discardableResult
    func receive(on other: SyncPermissionLibrary, _ macs: Macs, _ items: SyncInboundItem...) throws -> [SyncApplyOutcome] {
        try other.vault.applySyncItems(items, context: macs.context(excluded: try other.vault.syncHeldDigests()))
    }

    /// The single open conflict.
    func conflict(_ library: SyncPermissionLibrary, file: StaticString = #filePath,
                  line: UInt = #line) throws -> SyncConflict {
        let conflicts = try library.vault.syncConflicts()
        XCTAssertEqual(conflicts.count, 1, "one open conflict", file: file, line: line)
        return try XCTUnwrap(conflicts.first, file: file, line: line)
    }

    func resolve(_ library: SyncPermissionLibrary, _ conflict: SyncConflict, _ choice: SyncResolutionChoice,
                 using authenticator: ManagementAuthenticator = .allow) throws {
        try library.vault.resolveSyncConflict(itemID: conflict.itemID, source: conflict.source, choice: choice,
                                              renameSuffix: { $0 == 1 ? "(from B)" : "(from B \($0))" },
                                              using: authenticator)
    }

    /// Whether a permanent deletion, the person's or a purge's, may remove the credential.
    func allowsRemoval(_ library: SyncPermissionLibrary, _ id: String) throws -> Bool {
        let store = try library.store
        return try store.db.read { try store.allowsLocalSyncRemoval($0, credentialID: id) }
    }

    /// Builds, then confirms everything built, as a send whose saves all succeed.
    @discardableResult
    func send(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncItemVersion] {
        let built = try build(library, macs)
        try confirm(library, built)
        return built
    }
}
