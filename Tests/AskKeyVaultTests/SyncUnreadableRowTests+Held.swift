import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// A `sync_held` row that does not open. Its item, digest and reason are plaintext columns, so the version stays out and
/// counts as undecided, and whatever else the row said is gone until the version is held anew.
extension SyncUnreadableRowTests {
    private func breakHeld(_ library: SyncPermissionLibrary, _ item: SyncInboundItem) throws {
        try breakRow(library, "sync_held", "digest", item.version.digest.rawValue)
        XCTAssertEqual(try library.vault.syncStoredStatus().unreadableHolds, [item.version.itemID])
    }

    private func held(_ library: SyncPermissionLibrary) throws -> [SyncHeldRow] { try library.store.readSyncTables { try $0.heldRows() } }

    /// B's version of a credential of A's, withdrawn at B's removal.
    private func withdrawn(_ name: String) async throws
        -> (library: SyncPermissionLibrary, macs: Macs, first: SyncInboundItem, removed: SyncInboundItem, id: String) {
        let (library, macs) = try await makeMember(), item = Macs.id(name)
        let first = try macs.item("A", item, ["A": 4], content: Macs.credential(name, value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential(name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, first, removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [removed.version.digest])
        return (library, macs, first, removed, id)
    }

    /// A withdrawn version that the credential here still has is held anew by the next withdrawal, and can be decided. After
    /// a Discard there is nothing to ask: what this Mac has covers the version, whatever its row said.
    func testAWithdrawnVersionWhoseRowDoesNotOpenIsHeldAnew() async throws {
        let (library, macs, _, removed, id) = try await withdrawn("SYNTHETIC-ANEW")
        for isDecided in [false, true] {
            try breakHeld(library, removed)
            XCTAssertEqual(try library.vault.syncHolds(), SyncDecisionList(missingCount: 1))
            XCTAssertEqual(try library.vault.syncHeldDigests(), [removed.version.digest])
            try withdraw(library, macs)
            XCTAssertEqual(try receive(library, macs, removed), [.ignored])
            let holds = try library.vault.syncHolds()
            XCTAssertEqual(holds.map(\.digest), isDecided ? [] : [removed.version.digest])
            XCTAssertEqual(try library.row(id), isDecided ? .ask : .hidden)
            XCTAssertEqual(try value(library, id), isDecided ? "synthetic-a" : "synthetic-b")
            for hold in holds {
                try library.vault.decideSyncHolds([hold], choice: .discard, renameSuffix: { _, number in "\(number)" },
                                                  using: .allow)
            }
        }
    }

    /// One that never applied here is held anew when it arrives again.
    func testAnArrivalWhoseHeldRowDoesNotOpenIsHeldAnew() async throws {
        let (library, macs) = try await makeMember()
        try await macs.remove("B", by: "A")
        let removed = try macs.item("B", Macs.id("arrival"), ["B": 1], content: Macs.credential("SYNTHETIC-ARRIVAL"))
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        try breakHeld(library, removed)
        try withdraw(library, macs)
        XCTAssertEqual(try library.vault.syncHolds(), SyncDecisionList(missingCount: 1))
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        XCTAssertEqual(try library.vault.syncHolds().map(\.digest), [removed.version.digest])
        XCTAssertEqual(try library.vault.syncStoredStatus().unreadableHolds, [])
    }

    /// The person's Hide over the withdrawn version still moves onto A's version that covers it, as if the row opened.
    func testAChangeOverAVersionWhoseHeldRowDoesNotOpenMoves() async throws {
        for isBuilt in [false, true] {
            let (library, macs) = try await makeMember(), item = Macs.id("moved")
            let removed = try macs.item("B", item, ["A": 4, "B": 2], content: Macs.credential("SYNTHETIC-MOVED", value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, removed), [.applied])
            let id = try credentialID(library, item)
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            if isBuilt { XCTAssertEqual(try build(library, macs).count, 1) }
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            try breakHeld(library, removed)
            let covering = try macs.item("A", item, ["A": 5, "B": 2], content: Macs.credential("SYNTHETIC-MOVED", value: "synthetic-c"))
            XCTAssertEqual(try receive(library, macs, covering), [.applied], "built: \(isBuilt)")
            XCTAssertEqual(try library.vault.syncConflicts(), [])
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
            XCTAssertEqual(try intent(library, credential: id).base?.digest, covering.version.digest.rawValue)
            XCTAssertEqual(try library.row(id), .hidden)
        }
    }

    /// It still comes before the conflicts of its credential, whose other side it is.
    func testAConflictWaitsForAVersionWhoseHeldRowDoesNotOpen() async throws {
        let (library, macs, _, removed, _) = try await withdrawn("SYNTHETIC-FIRST")
        let branch = try macs.item("A", Macs.id("branch"), ["A": 5], kind: .branch, origin: removed.version.itemID,
                                   content: Macs.credential("SYNTHETIC-FIRST", value: "synthetic-branch"))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        XCTAssertEqual(try library.vault.syncConflicts().map(\.isReady), [false])
        try breakHeld(library, removed)
        XCTAssertEqual(try library.vault.syncConflicts().map(\.isReady), [false])
    }

    /// A send that waits for the decision on it goes on waiting.
    func testASendWaitsForAVersionWhoseHeldRowDoesNotOpen() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("waits")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-WAITS"))), [.applied])
        _ = try library.vault.updateTextCredential(id: try credentialID(library, item), .init(name: "SYNTHETIC-WAITS", value: "synthetic-here"),
                                                   using: .allow)
        let built = try XCTUnwrap(build(library, macs).first)
        try await macs.remove("B", by: "A")
        let removed = try macs.item("B", item, ["A": 1, "B": 2], content: Macs.credential("SYNTHETIC-WAITS", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, removed), [.held])
        XCTAssertTrue(try library.vault.waitSyncSend(itemID: item, digest: built.digest, on: .held(digest: removed.version.digest.rawValue)))
        XCTAssertEqual(try library.vault.syncSendsDue(), [])
        try breakHeld(library, removed)
        XCTAssertEqual(try library.vault.syncSendsDue(), [])
    }

    /// Content that only a newer reader understands stops every build of its item, and of no other, also when its row does
    /// not open. When it arrives again it is held anew.
    func testANewerFormatWhoseRowDoesNotOpenStopsOnlyItsOwnItem() async throws {
        let (library, macs) = try await makeMember()
        for name in ["newer", "other"] {
            XCTAssertEqual(try receive(library, macs, try macs.item("A", Macs.id(name), ["A": 1], content: Macs.credential("SYNTHETIC-\(name)"))),
                           [.applied])
            _ = try library.vault.updateTextCredential(id: try credentialID(library, Macs.id(name)),
                                                       .init(name: "SYNTHETIC-\(name)", value: "synthetic-here"), using: .allow)
        }
        let newer = try macs.item("A", Macs.id("newer"), ["A": 2], content: Data("{}".utf8), contentFormat: 2)
        XCTAssertEqual(try receive(library, macs, newer), [.newer])
        try breakHeld(library, newer)
        XCTAssertEqual(try build(library, macs).map(\.itemID), [Macs.id("other")])
        XCTAssertEqual(try receive(library, macs, newer), [.newer])
        XCTAssertEqual(try held(library).map(\.reason), [.newerFormat])
    }

    /// The loser of a name is passed over by the retry, and decided anew when it arrives again.
    func testACollisionWhoseRowDoesNotOpenIsDecidedAnew() async throws {
        let (library, macs) = try await makeMember()
        let id = try library.create("SYNTHETIC-TAKEN", .ask)
        let loser = try macs.item("A", Macs.id("loser"), ["A": 1], content: Macs.credential("SYNTHETIC-TAKEN"))
        XCTAssertEqual(try receive(library, macs, loser), [.collision])
        try breakHeld(library, loser)
        let context = try macs.context(here: "Here")
        XCTAssertEqual(try library.vault.retrySyncCollisions(context: context), [])
        XCTAssertEqual(try receive(library, macs, loser, frozen: true), [.restricted])
        XCTAssertEqual(try receive(library, macs, loser), [.collision])
        XCTAssertEqual(try library.vault.syncCollisions().map(\.itemID), [loser.version.itemID])
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-FREED", value: "synthetic"), using: .allow)
        XCTAssertEqual(try library.vault.retrySyncCollisions(context: context), [.applied])
        XCTAssertEqual(try held(library).count, 0)
    }
}
