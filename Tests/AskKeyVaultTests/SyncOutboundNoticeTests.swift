import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import XCTest
@testable import AskKeyVault

/// What the sender hears of (credential-sync spec → Sending → Schedule), and this Mac's own head as the sender finds it.
/// Synthetic values only.
final class SyncOutboundNoticeTests: SyncConflictTestCase {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        /// How many since it was last read.
        func take() -> Int {
            lock.withLock {
                defer { count = 0 }
                return count
            }
        }
    }

    /// Each change and decision is announced, once for a transaction, after it has committed. What sync writes is not, and
    /// neither is a change that is rolled back. The listener outlives the store.
    func testEachChangeIsAnnouncedOnce() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault, count = Count()
        let store = try library.store
        vault.onSyncChange { count.add() }
        let id = try library.create("SYNTHETIC-ONE", .ask)
        XCTAssertEqual(count.take(), 1)
        let built = try build(library, macs)
        try confirm(library, built)
        XCTAssertEqual(count.take(), 0, "a build and a confirmation")
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(count.take(), 1)
        for name in ["TWO", "THREE"] {
            _ = try vault.createTextCredential(.init(name: "SYNTHETIC-\(name)", value: "synthetic-value", groupName: "SYNTHETIC-GROUP"), using: .allow)
        }
        _ = count.take()
        try vault.deleteCredentialGroup("SYNTHETIC-GROUP", using: .allow)
        XCTAssertEqual(count.take(), 1, "two credentials in one transaction")

        struct Stop: Error {}
        let item = try XCTUnwrap(built.first).itemID
        XCTAssertThrowsError(try store.writeSyncTables { tables in
            try tables.saveIntent(try XCTUnwrap(tables.pendingIntent(item)).value)
            tables.noteChange()
            throw Stop()
        })
        XCTAssertEqual(count.take(), 0, "rolled back")
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(count.take(), 1, "the one that was rolled back left nothing behind")

        let (_, _, conflicted) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-CONFLICT")
        _ = count.take()
        try build(library, macs)
        XCTAssertEqual(count.take(), 0, "a branch")
        try resolve(library, try conflict(library), .keepTheOthers)
        XCTAssertEqual(count.take(), 1, "a decision about \(conflicted)")

        try vault.setSyncRecordsAside([.init(recordName: SyncRecordName.item(item).text, systemFields: nil)])
        XCTAssertEqual(count.take(), 0)
        XCTAssertEqual(try vault.ignoreSyncSetAsideRecords(using: .allow).count, 1)
        XCTAssertEqual(count.take(), 1, "Ignore")
        XCTAssertEqual(try vault.ignoreSyncSetAsideRecords(using: .allow), [])
        XCTAssertEqual(count.take(), 0, "nothing was ignored")

        try library.library.reopen()
        XCTAssertFalse(try library.store === store)
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(count.take(), 1, "another store")
    }

    func testAMacInNoLibraryAnnouncesNothing() throws {
        let library = try makeLibrary(), count = Count()
        library.vault.onSyncChange { count.add() }
        let id = try library.create("SYNTHETIC-ONE", .ask)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        XCTAssertEqual(count.take(), 0)
    }

    /// The next head replaces the record of the last one. Nothing is saved over a record of its name that this Mac has not
    /// read: one that was set aside, also when its marker does not open, or one that stays staged.
    func testThisMacsOwnHead() throws {
        let library = try makeLibrary(), vault = library.vault, admission = Macs.digest("synthetic admission")
        let binding = try XCTUnwrap(vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic").id)
        let identity = SoftwareDeviceIdentity()
        try library.bind([])
        let headID = Macs.id("head Here"), name = SyncRecordName.head(headID)
        func own() throws -> [Bool] {
            let own = try vault.syncOwnHead(of: admission, named: name)
            return [own.head != nil, own.systemFields == Data([5]), own.isHeldBack]
        }
        XCTAssertEqual(try own(), [false, false, false])
        let head = try SyncHead.make(libraryID: library.libraryID, headID: headID, memberAdmission: admission, counter: 3, epoch: 1, chainPosition: 0,
                                     chainDigest: Macs.digest("tip"), writtenAt: Date(timeIntervalSince1970: 1_800_000_000), versions: [],
                                     branches: [], identity: identity)
        var settlement = SyncHeadSettlement()
        settlement.read[admission] = (head, Data([5]))
        try vault.settleSyncHeads(settlement, binding: binding)
        XCTAssertEqual(try own(), [true, true, false])

        try vault.setSyncRecordsAside([.init(recordName: name.text, systemFields: Data([6]))])
        XCTAssertEqual(try own(), [true, false, true])
        _ = try vault.ignoreSyncSetAsideRecords(using: .allow)
        XCTAssertEqual(try own(), [true, false, false], "the ignored record is what it replaces")
        try library.store.db.write { try $0.execute(sql: #"UPDATE "sync_set_aside" SET "sealed" = x'00'"#) }
        XCTAssertEqual(try own().last, true, "nothing says that it was ignored")
        try vault.clearSyncSetAside(recordNames: [name.text])
        XCTAssertEqual(try own(), [true, true, false])
        try library.store.writeSyncTables { try $0.append(.inbound, [name.text], payload: Data([1])) }
        XCTAssertEqual(try own(), [true, true, true])
        try library.store.writeSyncTables { try $0.delete(.inbound) }

        try library.store.db.write { try $0.execute(sql: #"UPDATE "sync_heads" SET "sealed" = x'00'"#) }
        XCTAssertEqual(try own(), [false, false, false], "a head whose row does not open is made anew")
    }
}
