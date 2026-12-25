import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The decisions that the screens of sync ask for, on a member library ("Here") with other Macs. Synthetic values only.
class SyncDecisionTestCase: SyncConflictTestCase {
    typealias Change = (inout BackupSnapshot.Credential) -> Void

    /// Every way in which a membership ends.
    static let endings: [SyncBindingPayload.State] = [.left, .removed, .reset]

    /// Stores what a pass over the chain reads, so that the lists can name its Macs.
    func saveNames(_ library: SyncPermissionLibrary, _ macs: Macs) throws {
        let entries = macs.statements.compactMap { statement in
            statement.body.admitted.map {
                SyncMemberList.Entry(library: macs.libraryID, admission: statement.digest, device: $0.card.deviceID, name: $0.displayName,
                                     admittedAt: statement.createdAt, position: statement.position, signer: nil, departure: nil, isOnPath: true)
            }
        }
        try library.store.writeSyncTables { try $0.saveMembers(entries, of: macs.libraryID) }
    }

    /// Ends this Mac's membership: nothing is built, sent or confirmed from then on.
    func end(_ library: SyncPermissionLibrary, as state: SyncBindingPayload.State = .left) throws {
        try library.store.writeSyncTables { try $0.endBinding(state) }
    }

    /// Withdraws what the chain after its latest statement no longer makes eligible.
    @discardableResult
    func depart(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncDigest] {
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(), here: "Here"))
    }

    /// The single open hold.
    func hold(_ library: SyncPermissionLibrary, file: StaticString = #filePath, line: UInt = #line) throws -> SyncHold {
        let holds = try library.vault.syncHolds()
        XCTAssertEqual(holds.count, 1, "one open hold", file: file, line: line)
        return try XCTUnwrap(holds.first, file: file, line: line)
    }

    func decideHold(_ library: SyncPermissionLibrary, _ hold: SyncHold, _ choice: SyncHoldChoice) throws {
        try library.vault.decideSyncHolds([hold], choice: choice,
                                          renameSuffix: { _, number in "(from B \(number))" }, using: .allow)
    }

    /// Nothing takes a decision as its list gave it before what it shows changed.
    func assertChanged(_ library: SyncPermissionLibrary, _ old: SyncHold, _ message: String = "", file: StaticString = #filePath,
                       line: UInt = #line) {
        assertThrows(.changed, message, file: file, line: line) { try library.vault.syncSides(of: old) }
        assertThrows(.changed, message, file: file, line: line) { try library.vault.revealSyncSides(of: old, using: .allow) }
        for choice in old.choices {
            assertThrows(.changed, message, file: file, line: line) { try decideHold(library, old, choice) }
        }
    }

    func assertChanged(_ library: SyncPermissionLibrary, _ old: SyncConflict, _ message: String = "", file: StaticString = #filePath,
                       line: UInt = #line) {
        assertThrows(.changed, message, file: file, line: line) { try library.vault.syncSides(of: old) }
        assertThrows(.changed, message, file: file, line: line) { try library.vault.revealSyncSides(of: old, using: .allow) }
        for choice in old.choices {
            assertThrows(.changed, message, file: file, line: line) { try resolve(library, old, choice) }
        }
    }

    /// The content of a text credential named `name`, as a writer encodes it once `change` has changed it.
    static func content(_ name: String, _ change: Change = { _ in }) throws -> Data {
        var object = try SyncObjectCoding.storedCredential(try Macs.credential(name))
        change(&object)
        return try SyncObjectCoding.encode(object)
    }

    /// A's original of `name`, and B's branch of it, which is an open conflict here.
    func branchConflict(_ library: SyncPermissionLibrary, _ macs: Macs, _ name: String, mine: Change = { _ in },
                        theirs: Change) throws -> SyncConflict {
        let item = Macs.id(name), branch = Macs.id("branch of \(name)")
        let original = try macs.item("A", item, ["A": 1], content: Self.content(name, mine))
        let side = try macs.item("B", branch, ["B": 1], kind: .branch, origin: item, content: Self.content(name, theirs))
        XCTAssertEqual(try receive(library, macs, original, side), [.applied, .conflict], name)
        return try conflict(library, source: branch.rawValue)
    }

    /// Deletes the credential here for good, as the person does from the Recycle Bin.
    func deleteForGood(_ library: SyncPermissionLibrary, _ id: String) throws {
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
    }

    func edit(_ library: SyncPermissionLibrary, _ id: String, _ name: String, _ value: String = "synthetic-local") throws {
        _ = try library.vault.updateTextCredential(id: id, .init(name: name, value: value), using: .allow)
    }

    func assertThrows<T>(_ expected: SyncResolutionError, _ message: String = "", file: StaticString = #filePath, line: UInt = #line,
                         _ body: () throws -> T) {
        XCTAssertThrowsError(try body(), message, file: file, line: line) {
            XCTAssertEqual($0 as? SyncResolutionError, expected, message, file: file, line: line)
        }
    }
}
