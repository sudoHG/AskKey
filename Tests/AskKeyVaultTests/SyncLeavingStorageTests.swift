import AskKeyDevices
import os
import XCTest
@testable import AskKeyVault

/// What the Vault does for a Mac that leaves or removes another one (credential-sync spec → Removal, leaving, erase and
/// reset). Synthetic values only.
final class SyncLeavingStorageTests: SyncOutboundTestCase {
    /// The one that waits, and the next one.
    private var appends: [SyncPendingAppend] = []

    override func setUp() async throws {
        try await super.setUp()
        let macs = try Macs(libraryID: .random())
        try await macs.found("A", adding: ["B"])
        appends = macs.statements.map {
            SyncPendingAppend(statement: $0.bytes, envelopes: Data("envelopes".utf8), enrollmentTag: nil, recoveryEnvelope: nil)
        }
    }

    private func pending(_ library: SyncPermissionLibrary) throws -> SyncPendingAppend? {
        try library.store.readSyncTables { try $0.pendingAppend() }
    }

    /// A member with a credential, a mark, a statement that waits, and a freeze that lowered the credential to Ask.
    private func member() throws -> (library: SyncPermissionLibrary, id: String, binding: Data) {
        let library = try makeLibrary(), vault = library.vault
        let binding = try XCTUnwrap(vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic").id)
        let id = try library.create("SYNTHETIC-ONE", .allowed)
        try library.bind([id])
        try vault.storeSyncAppend(appends[0], binding: binding)
        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .ask)
        return (library, id, binding)
    }

    // MARK: The end on this Mac only

    /// The binding ends as after a Leave, and nothing that waits is ever sent. The credential keeps what the freeze made of
    /// it until the person chooses.
    func testAMemberEndsSyncOnThisMac() throws {
        let (library, id, _) = try member(), vault = library.vault
        let records = try library.store.readSyncTables { try $0.rows(.records).count }
        vault.endManagementSession()
        XCTAssertThrowsError(try vault.endSyncOnThisMac(), "no session")
        XCTAssertEqual(try vault.syncBinding()?.isMember, true)
        try vault.beginManagementSession(using: .allow)
        try vault.endSyncOnThisMac()
        XCTAssertEqual(try vault.syncBinding()?.state, .left)
        XCTAssertNil(try pending(library))
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.records).count }, records, "the mapping stays")
        XCTAssertEqual(try library.row(id), .ask)
        // Nothing is left to end.
        let binding = try vault.syncBinding()
        try vault.endSyncOnThisMac()
        XCTAssertEqual(try vault.syncBinding(), binding)
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try library.row(id), .allowed)
    }

    /// A row that does not open says nothing, so it goes unread, and with it what waits. The permission is the person's again.
    func testABindingThatDoesNotOpenGoesUnread() throws {
        for damage in ["a payload that nobody knows", "a row that does not open"] {
            let (library, id, _) = try member(), vault = library.vault
            if damage.hasPrefix("a payload") {
                try library.store.writeSyncTables { try $0.setState(.binding, Data([0])) }
            } else {
                try library.store.db.write { try $0.execute(sql: #"UPDATE "sync_state" SET "sealed" = x'00'"#) }
            }
            XCTAssertThrowsError(try vault.requireReadableSyncBinding(), damage)
            try vault.endSyncOnThisMac()
            XCTAssertNil(try vault.requireReadableSyncBinding(), damage)
            XCTAssertNil(try pending(library), damage)
            XCTAssertEqual(try library.row(id), .ask, damage)
            try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
            XCTAssertEqual(try library.row(id), .allowed, damage)
            // The next library can begin.
            _ = try vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic")
        }
    }

    /// A Mac that founds or joins is no member yet, so nothing of it stays, and one in no library has nothing to end.
    func testAnUnfinishedBindingGoes() throws {
        let library = try makeLibrary(), vault = library.vault
        try vault.endSyncOnThisMac()
        XCTAssertNil(try vault.syncBinding())
        _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
        try vault.endSyncOnThisMac()
        XCTAssertNil(try vault.syncBinding())
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.state).count }, 0)
    }

    /// Only a mark that does not open goes: nothing else would replace it, and this Mac could send nothing in a later library.
    /// A mark that opens is the floor of its counters. One that cannot be deleted keeps nothing from ending.
    func testTheCounterMark() throws {
        let device = try XCTUnwrap(DeviceID(rawValue: Data(repeating: 0x55, count: 16))), mark = SyncWriterMark(deviceID: device, mark: 1_024)
        for (isRefused, isStuck) in [(false, false), (true, false), (true, true)] {
            let (library, _, _) = try member(), vault = library.vault
            try vault.saveSyncWriterMark(mark)
            if isRefused { library.library.keys.deviceItems[.syncWriterMark] = Data([0]) }
            if isStuck { library.library.keys.refusedDeviceDeletion = .syncWriterMark }
            try vault.endSyncOnThisMac()
            XCTAssertEqual(try vault.syncBinding()?.state, .left)
            library.library.keys.refusedDeviceDeletion = nil
            guard isRefused else {
                XCTAssertEqual(try vault.syncWriterMark(), mark)
                continue
            }
            if isStuck {
                XCTAssertThrowsError(try vault.syncWriterMark())
                // The next library is ended in the same way.
                _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
                try vault.endSyncOnThisMac()
            }
            XCTAssertNil(try vault.syncWriterMark())
            try vault.saveSyncWriterMark(mark)
        }
    }

    // MARK: The Removes that were confirmed

    private func digest(_ byte: UInt8) throws -> SyncDigest { try XCTUnwrap(SyncDigest(rawValue: Data(repeating: byte, count: 32))) }

    /// They are kept until they are dropped, one for each target. A new one takes the place of one that has failed, and not of
    /// one that runs. Nobody orders one without the management session, or for a binding that is not the one that stands.
    func testTheOrders() throws {
        let (library, _, binding) = try member(), vault = library.vault, one = try digest(1), other = try digest(2)
        XCTAssertEqual(try vault.syncRemovalOrders(), [])
        let first = SyncRemovalOrder(target: one, exposure: .lostOrOutOfControl, clears: try digest(3))
        try vault.orderSyncRemoval(first, binding: binding)
        try vault.orderSyncRemoval(SyncRemovalOrder(target: one, exposure: .replacedOrReset), binding: binding)
        try vault.orderSyncRemoval(SyncRemovalOrder(target: other, exposure: .replacedOrReset, phase: .replacingKey), binding: binding)
        XCTAssertEqual(try vault.syncRemovalOrders(),
                       [first, SyncRemovalOrder(target: other, exposure: .replacedOrReset, phase: .replacingKey)])

        for phase in [SyncRemovalOrder.Phase.failed(.forkOpen), .failed(.transport(.rateLimited(retryAfter: 9))), .removedWithoutNewKey(isKeySet: true)] {
            try vault.changeSyncRemovals(binding: binding) { ($0[0].phase, $0[0].hasLostNewKey) = (phase, true) }
            XCTAssertEqual(try vault.syncRemovalOrders().first?.phase, phase)
            XCTAssertEqual(try vault.syncRemovalOrders().first?.hasLostNewKey, true)
        }
        let again = SyncRemovalOrder(target: one, exposure: .replacedOrReset)
        try vault.orderSyncRemoval(again, binding: binding)
        XCTAssertEqual(try vault.syncRemovalOrders().last, again)

        XCTAssertThrowsError(try vault.orderSyncRemoval(first, binding: Data([1]))) { XCTAssertEqual($0 as? SyncStorageError, .bindingEnded) }
        vault.endManagementSession()
        XCTAssertThrowsError(try vault.orderSyncRemoval(SyncRemovalOrder(target: try digest(4), exposure: .replacedOrReset), binding: binding))
        XCTAssertEqual(try vault.syncRemovalOrders().count, 2)
        try vault.changeSyncRemovals(binding: binding) { $0 = [] }
        XCTAssertNil(try library.store.readSyncTables { try $0.state(.removals) })
    }

    /// They end with the binding, however that ends, and none of an older copy of this Mac's database goes on.
    func testTheOrdersEndWithTheBinding() throws {
        enum End: CaseIterable { case onThisMac, unreadable, reset, restoredCopy }
        for end in End.allCases {
            let (library, _, binding) = try member(), vault = library.vault, store = try library.store
            try vault.orderSyncRemoval(SyncRemovalOrder(target: digest(1), exposure: .replacedOrReset), binding: binding)
            switch end {
            case .onThisMac: try vault.endSyncOnThisMac()
            case .unreadable:
                try store.writeSyncTables { try $0.setState(.binding, Data([0])) }
                try vault.endSyncOnThisMac()
            case .reset: try vault.resetDeviceIdentity()
            case .restoredCopy: try store.writeSyncTables { try $0.noteRestoredCopy(XCTUnwrap($0.binding())) }
            }
            XCTAssertNil(try store.readSyncTables { try $0.state(.removals) }, "\(end)")
        }
    }

    // MARK: The session

    /// A flow keeps the session it began in, and opens none: not after its end, and not in place of a later one.
    func testRenewingASession() throws {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let library = try makeLibrary(now: { time.withLock { $0 } }), vault = library.vault
        try vault.beginManagementSession(using: .allow)
        let session = try XCTUnwrap(vault.managementSessionID)
        for _ in 0..<10 {
            time.withLock { $0 += 299 }
            XCTAssertTrue(vault.renewManagementSession(session))
        }
        XCTAssertFalse(vault.renewManagementSession(session + 1))
        time.withLock { $0 += 301 }
        XCTAssertFalse(vault.renewManagementSession(session), "it has expired")
        try vault.beginManagementSession(using: .allow)
        XCTAssertFalse(vault.renewManagementSession(session), "another one is open")
        let next = try XCTUnwrap(vault.managementSessionID)
        XCTAssertNotEqual(next, session)
        vault.endManagementSession()
        XCTAssertFalse(vault.renewManagementSession(next))
        XCTAssertNil(vault.managementSessionID)
    }
}
