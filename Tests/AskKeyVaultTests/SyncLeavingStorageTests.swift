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

    // MARK: A statement that failed

    /// The note is on the stored statement, whose bytes stay as they were, and the next one has none. A row from before there
    /// was such a note reads as one without it.
    func testAStatementThatIsGivenUp() throws {
        let (library, _, binding) = try member(), vault = library.vault
        XCTAssertNil(try pending(library)?.isGivenUp)
        try vault.giveUpSyncAppend(binding: binding)
        var expected = appends[0]
        expected.isGivenUp = true
        XCTAssertEqual(try pending(library), expected)
        XCTAssertEqual(try vault.syncChainRows(binding: binding).append, expected)
        try vault.storeSyncAppend(appends[1], binding: binding)
        XCTAssertEqual(try pending(library), appends[1])
        try vault.storeSyncAppend(nil, binding: binding)
        try vault.giveUpSyncAppend(binding: binding)
        XCTAssertNil(try pending(library))
        XCTAssertThrowsError(try vault.giveUpSyncAppend(binding: Data([1]))) { XCTAssertEqual($0 as? SyncStorageError, .bindingEnded) }

        let earlier = try PropertyListSerialization.data(fromPropertyList: ["statement": Data([1])], format: .binary, options: 0)
        XCTAssertNil(try PropertyListDecoder().decode(SyncPendingAppend.self, from: earlier).isGivenUp)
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
