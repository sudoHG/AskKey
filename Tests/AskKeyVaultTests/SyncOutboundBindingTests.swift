import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Initialization and the intents it queues (credential-sync spec → Sending → Local changes; Permissions →
/// the table, Local create; Receiving → Groups): binding stores the library binding in the same
/// transaction, so every change after it records its intent; local credentials and stored groups are
/// creates; content a reader would refuse stays local. Synthetic values only.
final class SyncOutboundBindingTests: SyncOutboundTestCase {
    func testInitializationStoresTheBindingAndKeepsEachCreateCurrent() async throws {
        let library = try makeLibrary()
        let vault = library.vault
        let kept = try library.create("SYNTHETIC-KEPT", .allowed)
        let gone = try library.create("SYNTHETIC-GONE", .ask)
        let recycled = try library.create("SYNTHETIC-RECYCLED", .ask)
        try vault.deleteTextCredential(id: recycled, using: .allow)
        let keptItem = SyncID.random()
        func bind(_ allowRemote: Bool, _ bindings: [SyncPermissionBinding]) throws {
            try vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: allowRemote, bindings: bindings)
        }
        try bind(true, [.init(credentialID: kept, itemID: keptItem, binding: .local),
                        .init(credentialID: gone, itemID: .random(), binding: .local),
                        .init(credentialID: recycled, itemID: .random(), binding: .local)])
        XCTAssertEqual(try library.store.readSyncTables { try $0.boundLibraryID() }, library.libraryID)
        XCTAssertEqual(try intent(library, credential: kept).permission, .allowed)
        XCTAssertNotNil(try intent(library, credential: recycled).recycledAt, "uploaded as recycled")

        // Every change after the binding records its intent.
        _ = try vault.updateTextCredential(id: kept, .init(name: "SYNTHETIC-KEPT", value: "synthetic-edited",
                                                           permission: .allowed), using: .allow)
        XCTAssertEqual(try object(intent(library, credential: kept).revision).components.first?.value,
                       .text("synthetic-edited"), "an edit replaces the queued create's content")
        try vault.deleteTextCredential(id: gone, using: .allow)
        try vault.permanentlyDeleteRecycledTextCredential(id: gone, using: .allow)
        XCTAssertFalse(try intents(library).contains { $0.credentialID == gone }, "an unbuilt create and its delete cancel")
        XCTAssertFalse(try library.boundRecords().contains { $0.credentialID == gone })
        let later = try library.create("SYNTHETIC-LATER", .ask)
        XCTAssertEqual(try intent(library, credential: later).action, .create, "a later creation is bound")

        // Binding again with the setting off replaces the unbuilt create's permission, keeping its content.
        try bind(false, [.init(credentialID: kept, itemID: keptItem, binding: .local)])
        let rebound = try intent(library, credential: kept)
        XCTAssertEqual(rebound.permission, .ask, "a local create with the setting off publishes Ask")
        XCTAssertEqual(try object(rebound.revision).components.first?.value, .text("synthetic-edited"))
    }

    func testALocalBindingNeedsTheLibraryBinding() throws {
        let library = try makeLibrary()
        let id = try library.create("SYNTHETIC-UNBOUND", .ask)
        let store = try library.store
        XCTAssertThrowsError(try store.db.write { db in
            _ = try store.bindSyncPermission(db, credentialID: id, itemID: .random(), binding: .local, allowRemote: true)
        })
        XCTAssertEqual(try library.boundRecords(), [])
        XCTAssertEqual(try intents(library), [])
        try store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: .random()).encoded()) }
        XCTAssertThrowsError(try library.bind([id]), "a binding to another library is refused")
        XCTAssertEqual(try library.boundRecords(), [])
    }

    /// A credential bound while the Mac is frozen takes the freeze, though no other row is bound that could show it.
    func testABindingWhileFrozenTakesTheFreeze() throws {
        let library = try makeLibrary()
        let id = try library.create("SYNTHETIC-BOUND", .allowed)
        try library.bind([])
        try library.vault.setSyncFreeze(true, libraryID: library.libraryID)
        try library.bind([id])
        XCTAssertTrue(try library.state(id).contains(.freeze))
        XCTAssertEqual(try library.row(id), .ask)
        try library.vault.setSyncFreeze(false, libraryID: library.libraryID)
        XCTAssertEqual(try library.row(id), .allowed)
    }

    /// Astra R1-5: an empty group from before founding is an item created here.
    func testAStoredGroupFromBeforeFoundingOutlivesARemoteRemoval() async throws {
        let (library, macs) = try await makeSyncLibrary("A", adding: ["B", "Here"])
        try library.vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        try library.bind([])
        let created = try XCTUnwrap(try intents(library).first { $0.kind == SyncItemKind.group.rawValue })
        XCTAssertEqual(try groupObject(created.revision).name, "SYNTHETIC-TEAM")
        XCTAssertEqual(try record(library, try itemID(of: created))?.payload.createdHere, true)

        let remote = Macs.id("remote team")
        try receive(library, macs, try group(macs, "B", remote, ["B": 1], "SYNTHETIC-TEAM"))
        try receive(library, macs, try group(macs, "B", remote, ["B": 2], "SYNTHETIC-TEAM", present: false))
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-TEAM"])
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["SYNTHETIC-TEAM"], "created here, shown while empty")
    }

    /// Astra R2-2: supported historical content over today's limits stays local and is listed; the rest
    /// of the library initializes and builds.
    func testAHistoricalCredentialStaysLocalAndTheRestInitializes() async throws {
        let (library, macs) = try await makeSyncLibrary("A", adding: ["B", "Here"])
        let historical = try library.create("SYNTHETIC-HISTORICAL", .ask)
        var record = try XCTUnwrap(try library.store.fetchCredential(id: historical))
        record.encryptedPayload = try VaultCrypto.encrypt(String(repeating: "X", count: 5 * 1024 * 1024 + 1),
                                                          using: try library.library.key)
        try library.store.updateCredential(record)
        let current = try library.create("SYNTHETIC-CURRENT", .ask)
        try library.bind([historical, current])
        XCTAssertEqual(try library.boundRecords().count, 2)
        XCTAssertEqual(try library.vault.syncOutboundStatus(writer: here(macs)).notSynced, [historical: .invalid])
        let built = try build(library, macs)
        XCTAssertEqual(try built.map { try object($0.content).name }, ["SYNTHETIC-CURRENT"])
        XCTAssertEqual(try intents(library).map(\.credentialID), [historical], "its content stays queued, local")
    }

    /// Astra R2-1, Fable R2-1: a binding with no known version is no create here. Its first change is
    /// an update on no base, and Delete Permanently keeps the mapping and its marker, so the library's
    /// version never brings the credential back.
    func testAnUnknownItemDeletedForGoodKeepsItsMappingAndIsNeverResurrected() async throws {
        let (library, macs) = try await makeSyncLibrary("A", adding: ["B", "Here"])
        let id = try library.create("SYNTHETIC-UNKNOWN", .ask)
        let item = SyncID.random()
        try library.vault.initializeSyncPermissions(libraryID: library.libraryID, allowRemote: true, bindings: [
            .init(credentialID: id, itemID: item, binding: .arrival(remote: .ask))])
        try library.vault.deleteTextCredential(id: id, using: .allow)
        let recycle = try intent(library, credential: id)
        XCTAssertEqual(recycle.action, .update)
        XCTAssertNil(recycle.base)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        XCTAssertEqual(try intent(library, credential: id).action, .delete)
        XCTAssertEqual(try record(library, item)?.credentialID, id, "the mapping is kept")
        XCTAssertEqual(try record(library, item)?.payload.deleted, true)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [item])

        let tombstone = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(tombstone.contentFormat, SyncItemVersion.tombstoneFormat)
        let existing = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-UNKNOWN"))
        XCTAssertEqual(try receive(library, macs, existing), [.conflict], "delete versus edit, never applied")
        XCTAssertEqual(try library.vault.listTextCredentials().count + library.vault.listRecycledTextCredentials().count, 0)
    }
}
