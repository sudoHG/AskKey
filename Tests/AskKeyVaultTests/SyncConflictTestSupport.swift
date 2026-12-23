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

    /// The version of the item that this Mac's head lists.
    func listed(_ library: SyncPermissionLibrary, _ item: SyncID) throws -> SyncDigest? {
        try library.vault.syncHeadLists(libraryID: library.libraryID).versions.first { $0.itemID == item }?.digest
    }

    func resolve(_ library: SyncPermissionLibrary, _ conflict: SyncConflict, _ choice: SyncResolutionChoice,
                 using authenticator: ManagementAuthenticator = .allow) throws {
        try library.vault.resolveSyncConflict(conflict, choice: choice,
                                              renameSuffix: { $0 == 1 ? "(from B)" : "(from B \($0))" },
                                              using: authenticator)
    }

    /// Whether a permanent deletion, the person's or a purge's, may remove the credential.
    func allowsRemoval(_ library: SyncPermissionLibrary, _ id: String) throws -> Bool {
        let store = try library.store
        return try store.db.read { try store.allowsLocalSyncRemoval($0, credentialID: id) }
    }

    /// The version's vector is exactly the pointwise maximum of `vectors` with this Mac's entry raised: every
    /// other Mac's counter as the maximum has it, and one fresh counter of this Mac's (Fable R1-12).
    func assertFresh(_ version: SyncItemVersion, over vectors: [SyncVersionVector], _ macs: Macs,
                     file: StaticString = #filePath, line: UInt = #line) throws {
        let first = try XCTUnwrap(vectors.first, file: file, line: line)
        let merged = try vectors.dropFirst().reduce(first) { try $0.merged(with: $1) }
        let me = try here(macs)
        XCTAssertEqual(Set(version.vector.entries.filter { $0.device != me }), Set(merged.entries.filter { $0.device != me }),
                       "every other Mac's counter is the maximum's", file: file, line: line)
        XCTAssertGreaterThan(version.vector.counter(for: me), merged.counter(for: me), "one fresh entry", file: file, line: line)
    }

    /// `conflictOnTheOriginal`, then this Mac's branch built and confirmed.
    func ownBranchConflict(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String,
                           theirs: CredentialPermission = .ask) throws
        -> (remote: SyncInboundItem, other: SyncInboundItem, branch: SyncItemVersion, id: String) {
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, name, theirs: theirs)
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        return (remote, other, branch, id)
    }

    /// B's resolution of this Mac's branch, taking `value`, and its cleanup tombstone, with exact vectors.
    func resolverVersions(_ macs: Macs, remote: SyncInboundItem, other: SyncInboundItem, branch: SyncItemVersion,
                          value: String) throws -> (resolution: SyncInboundItem, cleanup: SyncInboundItem) {
        let item = remote.version.itemID, name = try object(remote.version.content).name
        let here = branch.vector.counter(for: try self.here(macs))
        let resolves = [other.version.digest, branch.digest]
        return (try macs.item("B", item, ["B": 3, "Here": here], resolves: resolves,
                              content: Macs.credential(name, value: value)),
                try macs.item("B", branch.itemID, ["B": 4, "Here": here], kind: .branch, origin: item,
                              resolves: resolves, content: nil))
    }

    /// The open conflict whose source is `source`, as the person would see it now.
    func conflict(_ library: SyncPermissionLibrary, source: Data, file: StaticString = #filePath,
                  line: UInt = #line) throws -> SyncConflict {
        try XCTUnwrap(try library.vault.syncConflicts().first { $0.source == source }, file: file, line: line)
    }

    /// Builds, then confirms everything built, as a send whose saves all succeed.
    @discardableResult
    func send(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncItemVersion] {
        let built = try build(library, macs)
        try confirm(library, built)
        return built
    }
}
