import AskKeyDevices
import XCTest
@testable import AskKeyVault

/// The library binding's life (credential-sync spec → Local storage). Synthetic values only.
final class SyncBindingTests: SyncOutboundTestCase {
    func testOnlyAMembersBindingRecordsIntents() throws {
        let library = try makeLibrary(), store = try library.store
        func isBound() throws -> Bool { try store.readSyncTables { try $0.isBound() } }
        library.vault.endManagementSession()
        XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic"), "no session")
        try library.vault.beginManagementSession(using: .allow)
        var ids = Set<Data>()
        for end in [SyncBindingPayload.State.left, .removed, .reset] {
            let binding = try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
            let id = try XCTUnwrap(binding.id)
            XCTAssertTrue(ids.insert(id).inserted, "the same library joined again is another binding")
            XCTAssertFalse(try isBound(), "not a member yet")
            XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic"), "one stands")
            XCTAssertEqual(try library.vault.syncApplyFailures(), [:], "a new binding has staged nothing yet")
            var settlement = SyncStageSettlement()
            settlement.failures = ["synthetic": 3]
            try library.vault.settleSyncStage(settlement, binding: id)
            XCTAssertEqual(try library.vault.syncApplyFailures(), ["synthetic": 3])
            try library.bind([])
            XCTAssertTrue(try isBound())
            XCTAssertEqual(try library.vault.syncBinding()?.id, id)
            try store.writeSyncTables { try $0.saveFreeze(.differs, capsRows: true) }
            try store.writeSyncTables { end == .reset ? try $0.deleteIdentityState() : try $0.endBinding(end) }
            XCTAssertEqual(try library.vault.syncBinding()?.state, end)
            XCTAssertNil(try library.vault.syncBinding()?.freeze, "nothing acts on it any more")
            XCTAssertNil(try library.vault.syncBinding()?.freezeCapsRows)
            XCTAssertFalse(try isBound())
            XCTAssertNil(try store.readSyncTables { try $0.boundLibraryID() })
            XCTAssertThrowsError(try library.bind([]), "an ended binding takes no credentials")
            XCTAssertThrowsError(try library.vault.stageSyncPage(.init(records: [], deletions: ["tip"]), binding: id)) {
                XCTAssertEqual($0 as? SyncStorageError, .bindingEnded)
            }
        }
    }

    func testABindingThisReaderCannotReadKeepsCaptureOnAndTheSettingOff() throws {
        let library = try makeLibrary(), store = try library.store
        try store.writeSyncTables { try $0.setState(.binding, Data("synthetic".utf8)) }
        XCTAssertTrue(try store.readSyncTables { try $0.isBound() })
        XCTAssertNil(try store.readSyncTables { try $0.boundLibraryID() })
        try library.vault.beginManagementSession(using: .allow)
        XCTAssertThrowsError(try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic"))
        try store.writeSyncTables { try $0.endBinding(.reset) }
        XCTAssertFalse(try store.readSyncTables { try $0.isBound() }, "a reset clears it")
        // The first payload, without the later fields, is a member's.
        try store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: library.libraryID).encoded()) }
        XCTAssertEqual(try store.readSyncTables { try $0.boundLibraryID() }, library.libraryID)
    }
}
