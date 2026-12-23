import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The intent reducer and building (credential-sync spec → Sending → Intents; Restriction-only
/// versions; Sealed records → Writer's cap), through local changes on a member, a restart, the
/// versions a build signs and what another Mac applies from them. Synthetic values only.
final class SyncIntentReducerTests: SyncOutboundTestCase {
    /// Seam 2: a Hide, unhide and notes edit with the setting off, across a restart.
    func testTheReducerAcrossARestart() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-REDUCED")
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try intent(library, credential: id).permission, .hidden, "a Hide publishes Hidden")
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try intents(library), [], "an unhide with the setting off publishes Ask, the base's: nothing new")
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-REDUCED", value: "synthetic-value",
                                                         privateNotes: "synthetic notes", permission: .allowed),
                                           using: .allow)

        try library.library.reopen()
        try vault.beginManagementSession(using: .allow)
        let pending = try intent(library, credential: id)
        XCTAssertEqual(pending.base?.digest, remote.version.digest.rawValue)
        XCTAssertEqual(pending.permission, .ask, "a notes edit keeps the intent's outbound permission")
        XCTAssertEqual(try object(pending.revision).privateNotes, "synthetic notes")
        XCTAssertEqual(try library.row(id), .allowed, "this Mac keeps its own Allow")

        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1)
        let content = try object(built.first?.content)
        XCTAssertEqual(content.permission, .ask)
        XCTAssertEqual(content.privateNotes, "synthetic notes")
        XCTAssertEqual(built.first?.vector.compare(remote.version.vector), .dominates)
        XCTAssertEqual(try intents(library), [])

        // With the setting off, Allow ↔ Ask every time publishes nothing.
        try confirm(library, built)
        try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try intents(library), [])
    }

    func testLaterChangesKeepTheBaseAndReplaceThePermissionAndRecycleState() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LATER")
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LATER", value: "synthetic-edited"), using: .allow)
        try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        try vault.deleteTextCredential(id: id, using: .allow)
        let recycled = try intent(library, credential: id)
        XCTAssertEqual(recycled.base?.digest, remote.version.digest.rawValue)
        XCTAssertEqual(recycled.permission, .allowed)
        XCTAssertNotNil(recycled.recycledAt)
        XCTAssertEqual(try object(recycled.revision).components.first?.value, .text("synthetic-edited"),
                       "the revision stays until content changes")

        try vault.restoreRecycledTextCredential(id: id, using: .allow)
        let restored = try intent(library, credential: id)
        XCTAssertNil(restored.recycledAt)
        let version = try XCTUnwrap(try build(library, macs).first)
        let content = try object(version.content)
        XCTAssertEqual(content.permission, .allowed)
        XCTAssertNil(content.deletedAt)
        XCTAssertEqual(content.components.first?.value, .text("synthetic-edited"))
    }

    /// Incoming restrictions change the row, never the revision.
    func testIncomingRestrictionsNeverEnterTheRevision() async throws {
        let (library, macs) = try await makeMember()
        let later = Date(timeIntervalSince1970: 1_900_000_000), sooner = Date(timeIntervalSince1970: 1_850_000_000)
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-EXPIRY", expiresAt: later)
        let shorter = try macs.item("B", Macs.id("SYNTHETIC-EXPIRY"), ["B": 2], content: Macs.credential(
            "SYNTHETIC-EXPIRY", expiresAt: sooner))
        XCTAssertEqual(try receive(library, macs, shorter, frozen: true), [.restricted])
        XCTAssertEqual(try library.vault.listTextCredentials().first { $0.id == id }?.expiresAt, sooner)

        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-EXPIRY", value: "synthetic-value",
                                                                 privateNotes: "synthetic notes", expiresAt: sooner),
                                                   using: .allow)
        XCTAssertEqual(try object(intent(library, credential: id).revision).expiresAt, later,
                       "the expiry this Mac did not change stays its own")
        XCTAssertEqual(try library.vault.listTextCredentials().first { $0.id == id }?.expiresAt, sooner,
                       "the row keeps the restriction")
        XCTAssertEqual(try receive(library, macs, shorter), [.conflict], "the staged arrival meets the pending edit")
    }

    /// Seam 2: a restriction-only send with queued content, across a restart.
    func testARestrictionOnlySendKeepsTheQueuedContent() async throws {
        let (library, macs) = try await makeMember()
        let vault = library.vault
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-FROZEN")
        _ = try vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-FROZEN", value: "synthetic-queued"), using: .allow)
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)

        let restriction = try XCTUnwrap(try build(library, macs, frozen: true).first)
        let restricted = try object(restriction.content)
        XCTAssertEqual(restricted.permission, .hidden)
        XCTAssertEqual(restricted.components.first?.value, .text("synthetic-value"), "never the queued content")
        XCTAssertEqual(restriction.vector.compare(remote.version.vector), .dominates)
        XCTAssertEqual(try intent(library, credential: id).base?.digest, remote.version.digest.rawValue, "the intent stays")
        XCTAssertEqual(try build(library, macs, frozen: true), [], "one version awaits confirmation")

        try library.library.reopen()
        try vault.beginManagementSession(using: .allow)
        try confirm(library, [restriction])
        XCTAssertEqual(try intent(library, credential: id).base?.digest, restriction.digest.rawValue,
                       "its base moves to the confirmed restriction")
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden),
                       "the confirmed Hidden fulfils the Hide intent")

        let full = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(full.vector.compare(restriction.vector), .dominates)
        XCTAssertEqual(try object(full.content).components.first?.value, .text("synthetic-queued"))

        let other = try makeLibrary()
        try other.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
        XCTAssertEqual(try other.vault.applySyncItems([remote, arrival(restriction), arrival(full)], context: macs.context()),
                       [.applied, .applied, .applied])
        let seen = try XCTUnwrap(try other.vault.listTextCredentials().first)
        XCTAssertEqual(try other.vault.revealTextCredential(id: seen.id, using: .allow).value, "synthetic-queued")
        XCTAssertEqual(seen.permission, .hidden)
    }

    /// Decision Q1: content over the writer's cap stays local and publishes only its restrictions.
    func testContentOverTheWritersCapStaysLocalAndPublishesItsRestrictions() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LARGE")
        let notes = String(repeating: "n", count: SyncWriterCap.paddedCount - SyncWriterCap.reserve / 2)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LARGE", value: "synthetic-value",
                                                                 privateNotes: notes), using: .allow)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        XCTAssertEqual(try library.vault.syncOutboundStatus(writer: try macs.identity("Here").deviceID).notSynced, [id: .tooLarge])

        let restriction = try XCTUnwrap(try build(library, macs).first)
        let content = try object(restriction.content)
        XCTAssertNotNil(content.deletedAt, "the recycle is published")
        XCTAssertEqual(content.privateNotes, "", "the oversized content is not")
        XCTAssertEqual(restriction.vector.compare(remote.version.vector), .dominates)
        XCTAssertEqual(try intents(library).count, 1, "the content stays queued")
    }

    func testTheWritersCapMeasuresTheInnerItBuilds() async throws {
        let (library, macs) = try await makeMember()
        try library.create("SYNTHETIC-MEASURED", .ask)
        let version = try XCTUnwrap(try build(library, macs).first)
        XCTAssertEqual(SyncWriterCap.innerCount(vectorCount: version.vector.entries.count, resolvesCount: 0,
                                                contentCount: version.content.count), version.bytes.count)
        let bound = SyncWriterCap.paddedCount - 4 - SyncWriterCap.reserve
            - SyncWriterCap.innerCount(vectorCount: 1, resolvesCount: 0, contentCount: 0)
        XCTAssertTrue(SyncWriterCap.fits(vectorCount: 1, contentCount: bound))
        XCTAssertFalse(SyncWriterCap.fits(vectorCount: 1, contentCount: bound + 1))
        XCTAssertEqual(SyncWriterCap.paddedCount, 32 << 20)

        // Astra R1-8: the writer's own entry is replaced, not added again.
        let me = try here(macs)
        XCTAssertEqual(SyncWriterCap.vectorCount(base: version.vector, writer: me), 1)
        XCTAssertEqual(SyncWriterCap.vectorCount(base: version.vector, writer: try macs.identity("B").deviceID), 2)
        XCTAssertEqual(SyncWriterCap.vectorCount(base: nil, writer: me), 1)
    }

    /// Astra R1-2, Fable R1-3: an edit made while a built version awaits confirmation publishes this
    /// Mac's newest permission, not the synced one, which moves only at confirmation.
    func testAnEditBeforeConfirmationPublishesThisMacsNewestPermission() async throws {
        let (library, macs) = try await makeMember(allowRemote: false)
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-UNHIDDEN", permission: .hidden)
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try intent(library, credential: id).permission, .ask)
        XCTAssertEqual(try build(library, macs).count, 1, "built, its confirmation still to come")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-UNHIDDEN", value: "synthetic-value",
                                                                 privateNotes: "synthetic notes"), using: .allow)
        XCTAssertEqual(try intent(library, credential: id).permission, .ask, "the unhide is not undone")
    }

    /// Fable R1-6 and R1-8b: nothing is signed for another library, with a counter at or below this
    /// Mac's entry in the base, or with a recycle time that does not read.
    func testABuildRefusesAnotherLibraryAStaleCounterOrAnUnreadableRecycleTime() async throws {
        let (library, macs) = try await makeMember()
        let id = try library.create("SYNTHETIC-GUARDED", .ask)
        XCTAssertThrowsError(try build(library, macs, libraryID: .random())) {
            XCTAssertEqual($0 as? SyncBuildError, .otherLibrary)
        }
        try confirm(library, try build(library, macs))
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-GUARDED", value: "synthetic-two"),
                                                   using: .allow)
        XCTAssertThrowsError(try build(library, macs, counter: { 1 })) {
            XCTAssertEqual($0 as? SyncBuildError, .staleCounter)
        }
        XCTAssertEqual(try intents(library).count, 1, "the intent stays")
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])

        let item = try itemID(of: try intent(library, credential: id))
        try library.store.writeSyncTables { tables in
            var intent = try XCTUnwrap(try tables.pendingIntent(item)).value
            intent.recycledAt = "synthetic-not-a-time"
            try tables.saveIntent(intent)
        }
        XCTAssertThrowsError(try build(library, macs), "never published as not recycled")
    }

    /// Fable R1-1: a content intent whose credential is gone builds nothing.
    func testAContentIntentWhoseCredentialIsGoneBuildsNothing() async throws {
        let (library, macs) = try await makeMember()
        let (_, id) = try remoteCredential(library, macs, "SYNTHETIC-VANISHED")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-VANISHED", value: "synthetic-edit"),
                                                   using: .allow)
        // A path that missed capture, simulated: the row goes and the content intent stays.
        try library.store.writeSyncTables { tables in _ = try CredentialRecord.deleteOne(tables.db, key: id) }
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertEqual(try intents(library).count, 1)
    }
}
