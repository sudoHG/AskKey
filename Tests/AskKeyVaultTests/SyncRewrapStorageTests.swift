import AskKeyDevices
import XCTest
@testable import AskKeyVault

/// Which versions a member saves again under a new epoch, and what keeps the epoch of a record that no item row stands for
/// (credential-sync spec → Sending → Rewraps, Retiring an epoch). Synthetic values only.
final class SyncRewrapStorageTests: SyncApplyTestCase {
    typealias Macs = SyncApplyMacs

    /// The rotator's head lists what it saves itself: the same version, or one that covers it. Anything else is left to
    /// whoever has it.
    func testWhichVersionsAreSavedAgain() async throws {
        let (_, macs) = try await makeSyncLibrary(), item = Macs.id("item"), content = try Macs.credential("SYNTHETIC-ONE")
        func version(_ counters: [String: UInt64], of id: SyncID? = nil) throws -> SyncItemVersion {
            try macs.item("B", id ?? item, counters, content: content).version
        }
        func listed(_ version: SyncItemVersion) -> SyncRewraps {
            .besides([version.itemID: .init(itemID: version.itemID, vector: version.vector, digest: version.digest)])
        }
        let mine = try version(["B": 2]), other = Macs.id("other")
        XCTAssertFalse(SyncRewraps.none.include(mine))
        XCTAssertTrue(SyncRewraps.all.include(mine))
        XCTAssertTrue(SyncRewraps.besides([:]).include(mine))
        XCTAssertTrue(listed(try version(["B": 2], of: other)).include(mine))
        XCTAssertFalse(listed(mine).include(mine))
        XCTAssertFalse(listed(try version(["B": 3])).include(mine))
        XCTAssertTrue(listed(try version(["B": 1])).include(mine))
        XCTAssertTrue(listed(try version(["B": 1, "A": 1])).include(mine))
    }

    /// The cleanup that closed a branch is saved again as no restriction, like the first time. A deletion is one.
    func testACleanupIsNoRestriction() async throws {
        let (library, macs) = try await makeSyncLibrary(), item = Macs.id("item"), id = Macs.id("branch"), gone = Macs.id("gone")
        try library.store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded()) }
        let content = try Macs.credential("SYNTHETIC-ONE")
        let original = try macs.item("B", item, ["B": 1], content: content)
        let branch = try macs.item("C", id, ["C": 1], kind: .branch, origin: item, content: content)
        let cleanup = try macs.item("B", id, ["B": 2, "C": 1], kind: .branch, origin: item,
                                    resolves: [original.version.digest, branch.version.digest], content: nil)
        try apply(library, macs, original, branch, cleanup, macs.item("B", gone, ["B": 1], content: Macs.credential("SYNTHETIC-TWO")),
                  macs.item("B", gone, ["B": 2], content: nil))
        let due = try library.vault.syncRepairs(under: 2, except: [], rewrapping: .all, at: Date()).due
        XCTAssertEqual(Set(due.map(\.itemID)), [item, id, gone])
        XCTAssertEqual(due.filter(\.restricts).map(\.itemID), [gone])
    }

    /// The original covers a branch that comes after it, so the branch gets no row. Its record is there under the first
    /// epoch, until another one or none is.
    func testARecordWithoutAnItemRowKeepsItsEpoch() async throws {
        let (library, macs) = try await makeSyncLibrary(), origin = Macs.id("origin"), id = Macs.id("branch"), libraryID = library.libraryID
        _ = try library.vault.beginSyncBinding(libraryID: libraryID, userRecordName: "synthetic-account")
        func epochs() throws -> SyncWrapEpochs { try library.vault.syncWrapEpochs(libraryID: libraryID) }
        func branch(under epoch: UInt32) throws -> SyncInboundItem {
            let version = try macs.item("B", id, ["B": 1], kind: .branch, origin: origin, content: Macs.credential("SYNTHETIC-ONE")).version
            return SyncInboundItem(version: version, wrapEpoch: epoch, systemFields: Data([UInt8(epoch)]))
        }
        try apply(library, macs, macs.item("B", origin, ["B": 2], content: Macs.credential("SYNTHETIC-ONE"), wrapEpoch: 3))
        XCTAssertEqual(try epochs().items, [3])
        for epoch in [1, 2] as [UInt32] {
            try apply(library, macs, branch(under: epoch))
            XCTAssertNil(try record(library, id))
            XCTAssertEqual(try epochs().items, [epoch, 3])
            XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 3), [id])
        }
        XCTAssertTrue(try epochs().isCertain)
        // A row that does not open says nothing, and stays so.
        let noted = try library.store.readSyncTables { try $0.state(.unrecorded) }
        try library.store.writeSyncTables { try $0.setState(.unrecorded, Data("synthetic".utf8)) }
        XCTAssertFalse(try epochs().isCertain)
        try apply(library, macs, branch(under: 1))
        XCTAssertFalse(try epochs().isCertain)
        try library.store.writeSyncTables { try $0.setState(.unrecorded, XCTUnwrap(noted)) }
        XCTAssertEqual(try epochs().items, [2, 3])
        try library.store.writeSyncTables { try $0.forgetServerRecord(id) }
        XCTAssertEqual(try epochs().items, [3])
        XCTAssertTrue(try epochs().isCertain)

        // Another library has epochs of its own.
        try apply(library, macs, branch(under: 1))
        try library.store.writeSyncTables { try $0.endBinding(.left) }
        _ = try library.vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic-account")
        XCTAssertNil(try library.store.readSyncTables { try $0.state(.unrecorded) })
    }
}
