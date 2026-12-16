import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c item 31, the test gaps #455 (Astra R1-6, Fable R1-11) and #457 (Fable R1-2) left: file and bundle
/// credentials through the apply, an agent operation waiting on the apply's background change, a frozen restore
/// and a longer expiry, a branch made from a deletion, a restore refused by a local-only conflict, and a collision
/// closed by its writer's departure. Synthetic values only.
final class SyncApplyCoverageTests: SyncConflictTestCase {
    /// A file credential and a bundle from another Mac apply as their content, and a later version of each replaces it.
    func testFileAndBundleCredentialsApplyThroughTheVersionRule() async throws {
        let (library, macs) = try await makeMember()
        let source = try makeLibrary()
        let file = try source.vault.createFileCredential(.init(
            name: "SYNTHETIC-FILE", snapshot: try FileImport.FrozenFile(originalFilename: "synthetic.pem",
                                                                       bytes: Data("synthetic-file".utf8))), using: .allow)
        let bundle = try source.vault.createBundleCredential(.init(name: "SYNTHETIC-BUNDLE", components: [
            CredentialComponentInput(name: "USER", value: .text("synthetic-user")),
            CredentialComponentInput(name: "KEY", value: .file(filename: "synthetic.key", bytes: Data("synthetic-key".utf8)))
        ]), using: .allow)
        for (index, id) in [file.id, bundle.id].enumerated() {
            let item = Macs.id("shaped \(index)")
            let first = try snapshot(source, id)
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: try SyncObjectCoding.encode(first))),
                           [.applied])
            XCTAssertTrue(try snapshot(library, try credentialID(library, item)).hasSameContent(as: first))
            var changed = first
            changed.components = changed.components.map { component in
                guard case .file(let filename, _) = component.value else { return component }
                var replaced = component
                replaced.value = .file(filename: filename, bytes: Data("synthetic-rotated".utf8))
                return replaced
            }
            XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: try SyncObjectCoding.encode(changed))),
                           [.applied])
            XCTAssertTrue(try snapshot(library, try credentialID(library, item)).hasSameContent(as: changed))
        }
    }

    /// An agent operation that starts while an apply holds the background exclusive change waits for it, and is
    /// neither refused nor shown a pause.
    func testAnAgentOperationWaitsForTheApplysBackgroundChange() async throws {
        let (library, macs) = try await makeMember()
        let context = try macs.context(here: "Here")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let apply = ConcurrentWork {
            _ = try library.vault.applySyncStep(context: context) { _, _, _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
                return SyncApplyStep(outcomes: [], changed: [], groupsChanged: false)
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(try library.vault.isAgentAccessPaused())
        let catalog = ConcurrentWork { try library.vault.brokerCredentialCatalog().map(\.name) }
        XCTAssertTrue(catalog.started())
        XCTAssertFalse(catalog.finished(within: 0.3), "held, not refused")
        release.signal()
        XCTAssertNoThrow(try apply.get(within: 5))
        XCTAssertNoThrow(try catalog.get(within: 5))
        XCTAssertFalse(try library.vault.isAgentAccessPaused())
    }

    /// While frozen, a dominating version that restores a recycled credential and lengthens its expiry applies
    /// neither: both loosen. Offered again after the thaw, it applies.
    func testAFrozenMacNeverRestoresOrLengthensTheExpiryOfADominatingVersion() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("frozen restore")
        let shorter = Date(timeIntervalSince1970: 1_900_000_000), longer = Date(timeIntervalSince1970: 1_950_000_000)
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(
            "SYNTHETIC-FROZEN-RESTORE", expiresAt: shorter, deletedAt: Date(timeIntervalSince1970: 1_800_000_200))))
        let id = try credentialID(library, item)
        XCTAssertNotNil(try stored(library, id).deletedAt)
        let restored = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-FROZEN-RESTORE",
                                                                                     expiresAt: longer))
        XCTAssertEqual(try apply(library, macs, restored, frozen: true), [.restricted])
        XCTAssertNotNil(try stored(library, id).deletedAt, "still recycled")
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: shorter), "the shorter expiry")
        XCTAssertEqual(try apply(library, macs, restored), [.applied])
        XCTAssertNil(try stored(library, id).deletedAt)
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: longer))
    }

    /// A branch made from a deletion is a delete-versus-edit conflict on its origin: its tombstone caps nothing but
    /// recycles the row, and its cleanup takes both back out.
    func testABranchMadeFromADeletionIsAConflictUntilItsCleanup() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-DELETED-BRANCH")
        let branch = try macs.item("B", Macs.id("deleted branch"), ["B": 2], kind: .branch, origin: remote.version.itemID,
                                   content: nil)
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        XCTAssertEqual(try conflict(library).kind, .deletedThere)
        XCTAssertEqual(try library.state(id).reasons.map(\.cap), [.allowed], "a tombstone caps nothing")
        XCTAssertNotNil(try stored(library, id).deletedAt, "its recycle applies")
        let cleanup = try macs.item("B", branch.version.itemID, ["B": 3], kind: .branch, origin: remote.version.itemID,
                                    resolves: [remote.version.digest, branch.version.digest], content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertEqual(try library.vault.syncConflicts(), [])
        XCTAssertEqual(try library.state(id).reasons, [])
        XCTAssertNil(try stored(library, id).deletedAt)
    }

    /// #457 Fable R1-2: a restore of a credential whose item holds a tombstone is refused while a local-only conflict
    /// stays open on that item, as any open decision refuses it.
    func testALocalOnlyConflictRefusesARestoreAsANewItem() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("local-only restore")
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-LOCAL-ONLY")))
        let id = try credentialID(library, item)
        try apply(library, macs, try macs.item("B", item, ["B": 2], content: nil))
        try library.vault.addSyncRestriction(.conflict(source: Data(repeating: 5, count: 32), cap: .ask, isLocalOnly: true),
                                             credentialIDs: [id])
        assertRefused(try library.vault.restoreRecycledTextCredential(id: id, using: .allow), "a local-only conflict")
        XCTAssertEqual(try record(library, item)?.credentialID, id, "still the deleted item's")
    }

    /// #457 Fable R1-2: a held collision whose writer is removed closes on the retry, where the ended admission holds
    /// it instead; its `collision` reason goes and an undecided hold opens.
    func testACollisionWhoseWriterIsRemovedClosesIntoAHold() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("collision removed")
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-MINE")))
        let id = try credentialID(library, item)
        try library.create("SYNTHETIC-TAKEN", .ask)
        let collision = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-TAKEN"))
        XCTAssertEqual(try apply(library, macs, collision), [.collision])
        try await macs.remove("B", by: "A")
        let context = try macs.context(excluded: try library.vault.syncHeldDigests())
        XCTAssertEqual(try library.vault.retrySyncCollisions(context: context), [.held])
        XCTAssertEqual(try library.vault.syncCollisions(), [])
        XCTAssertFalse(try library.state(id).contains(.collision))
        XCTAssertEqual(try library.state(id).holds, [collision.version.digest.rawValue])
    }

    /// #467 Astra R2-2, with Fable R1-5 = Astra R1-4: Rename and Keep Both of a collision write the arriving row with
    /// every other decision still open on the item. An independent deletion branch keeps it recycled, and another
    /// branch keeps its earlier expiry, each until it is resolved. The version published is the arriving one under
    /// its new name: its own expiry, not recycled.
    func testACollisionChoiceKeepsTheLimitsOfTheItemsOtherOpenDecisions() async throws {
        for choice in [SyncCollisionChoice.rename("SYNTHETIC-LIMITS-RENAMED"), .keepBoth] {
            let (library, macs) = try await makeMember()
            let item = Macs.id("collision limits \(choice)")
            let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-LIMITS"))
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            let id = try credentialID(library, item)
            let expiry = Date(timeIntervalSince1970: 1_900_000_000)
            let deleting = try macs.item("B", Macs.id("deleting branch \(choice)"), ["A": 1, "B": 1], kind: .branch,
                                         origin: item, content: nil)
            let expiring = try macs.item("B", Macs.id("expiring branch \(choice)"), ["A": 1, "B": 2], kind: .branch,
                                         origin: item, content: Macs.credential("SYNTHETIC-LIMITS", value: "synthetic-b",
                                                                                expiresAt: expiry))
            XCTAssertEqual(try receive(library, macs, deleting, expiring), [.conflict, .conflict])
            XCTAssertNotNil(try stored(library, id).deletedAt)
            _ = try library.create("SYNTHETIC-LIMITS-TAKEN", .ask)
            let arrivingExpiry = Date(timeIntervalSince1970: 2_000_000_000)
            XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 2], content: Macs.credential(
                "SYNTHETIC-LIMITS-TAKEN", value: "synthetic-a2", expiresAt: arrivingExpiry))), [.collision])
            let collision = try XCTUnwrap(try library.vault.syncCollisions().first)
            try library.vault.resolveSyncCollision(itemID: item, digest: collision.digest, choice: choice,
                                                   renameSuffix: { "(from A \($0))" }, using: .allow)
            XCTAssertEqual(try record(library, item)?.payload.applied?.version().digest, collision.digest, "\(choice)")
            XCTAssertNotNil(try stored(library, id).deletedAt, "\(choice): the deletion branch keeps it recycled")
            XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: expiry),
                           "\(choice): the other branch's earlier expiry")
            let published = try XCTUnwrap(try build(library, macs).first { $0.itemID == item }, "\(choice)")
            let arriving = try object(published.content)
            XCTAssertEqual(arriving.name, try snapshot(library, id).name, "\(choice): under its new name")
            XCTAssertNotEqual(arriving.name, "SYNTHETIC-LIMITS-TAKEN", "\(choice)")
            XCTAssertEqual(arriving.components.first?.value, .text("synthetic-a2"), "\(choice)")
            XCTAssertNil(arriving.deletedAt, "\(choice): not recycled")
            XCTAssertEqual(arriving.expiresAt, arrivingExpiry, "\(choice): the arriving expiry")
            try confirm(library, [published])
            let cleanup = try macs.item("A", deleting.version.itemID, ["A": 3, "B": 1], kind: .branch, origin: item,
                                        resolves: [first.version.digest, deleting.version.digest], content: nil)
            XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
            XCTAssertNil(try stored(library, id).deletedAt, "\(choice): restored once the deletion is resolved")
            XCTAssertEqual(try value(library, id), "synthetic-a2", "\(choice)")
            XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: expiry),
                           "\(choice): the other branch is still open")
            let expired = try macs.item("A", expiring.version.itemID, ["A": 4, "B": 2], kind: .branch, origin: item,
                                        resolves: [first.version.digest, expiring.version.digest], content: nil)
            XCTAssertEqual(try receive(library, macs, expired), [.closedBranch])
            XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: arrivingExpiry),
                           "\(choice): the arriving expiry once the other branch is resolved")
        }
    }

    // MARK: Helpers

    private func snapshot(_ library: SyncPermissionLibrary, _ id: String) throws -> BackupSnapshot.Credential {
        let store = try library.store
        return try store.db.read { db in
            let record = try XCTUnwrap(try CredentialRecord.fetchOne(db, key: id))
            return try store.authenticatedCredential(record).snapshotCredential(
                key: try store.requireCredentialAuthenticationKey())
        }
    }
}
