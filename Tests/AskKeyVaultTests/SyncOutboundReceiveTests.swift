import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What the receive transaction does with this Mac's unsent changes (credential-sync spec → Items →
/// Versions, Unsent changes; Receiving; Tombstones): the items #455 and #457 handed over. An arrival is
/// compared with this Mac's newest version, sent or not; nothing replaces a pending intent, an unknown
/// version or a credential deleted here for good. Synthetic values only.
final class SyncOutboundReceiveTests: SyncOutboundTestCase {
    /// #455 Astra R1-2: an arrival is compared with this Mac's pending intent, then its built version.
    func testAnArrivalIsComparedWithThisMacsPendingIntentAndBuiltVersion() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-PENDING")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-PENDING", value: "synthetic-local"),
                                                   using: .allow)
        let item = remote.version.itemID
        let newer = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-PENDING", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, newer), [.conflict], "nothing dominates a pending intent")
        XCTAssertEqual(try value(library, id), "synthetic-local", "the local edit stays")
        let sibling = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-PENDING", value: "synthetic-c"))
        XCTAssertEqual(try receive(library, macs, sibling), [.ignored], "covered by the base and this Mac's entry")

        let (otherRemote, otherID) = try remoteCredential(library, macs, "SYNTHETIC-BUILT")
        try library.vault.updateCredentialPermission(id: otherID, permission: .allowed, using: .allow)
        let built = try XCTUnwrap(try build(library, macs).first { $0.itemID == otherRemote.version.itemID })
        XCTAssertEqual(try receive(library, macs, arrival(built)), [.confirmed], "its own version, fetched")
        XCTAssertEqual(try record(library, built.itemID)?.payload.applied?.bytes, built.bytes)
        let after = try macs.item("B", built.itemID, ["B": 2, "Here": 1], content: Macs.credential(
            "SYNTHETIC-BUILT", value: "synthetic-after"))
        XCTAssertEqual(try receive(library, macs, after), [.applied], "a version built on it applies")
        XCTAssertEqual(try value(library, otherID), "synthetic-after")
    }

    /// #455 Fable R1-4: a credential bound with no known version is unknown, not absent.
    func testACredentialBoundWithNoKnownVersionTakesNoArrivalUnseen() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let id = try library.create("SYNTHETIC-UNKNOWN", .ask)
        try library.bind([id], as: .arrival(remote: .ask))
        let itemID = try XCTUnwrap(try library.boundRecords().first?.itemID)
        let arrival = try macs.item("B", itemID, ["B": 1], content: Macs.credential("SYNTHETIC-UNKNOWN", value: "synthetic-b"))
        XCTAssertEqual(try apply(library, macs, arrival), [.conflict])
        XCTAssertEqual(try value(library, id), "synthetic-SYNTHETIC-UNKNOWN")
    }

    /// #455 Fable R1-7, #457 Fable R1-3 and Astra R1-7: a credential deleted here for good is never
    /// recreated by an arrival, keeps its deletion marker, and its mapping keeps state and holds.
    func testACredentialDeletedHereForGoodIsNeverRecreated() async throws {
        // A member compares with its pending delete.
        let (member, memberMacs) = try await makeMember()
        let (remote, id) = try remoteCredential(member, memberMacs, "SYNTHETIC-GONE")
        try member.vault.deleteTextCredential(id: id, using: .allow)
        try member.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        let edit = try memberMacs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential("SYNTHETIC-GONE"))
        XCTAssertEqual(try receive(member, memberMacs, edit), [.conflict])
        XCTAssertEqual(try member.vault.listRecycledTextCredentials().map(\.id) + member.vault.listTextCredentials().map(\.id), [])
        XCTAssertEqual(try member.vault.syncTombstonesOwed(), [remote.version.itemID])

        // With no intent, a dominating version stays staged; the mapping keeps its state and holds.
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("gone")
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-KEPT")))
        let kept = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: kept, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: kept, using: .allow)
        let dominating = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-KEPT"))
        XCTAssertEqual(try apply(library, macs, dominating), [.staged])
        XCTAssertEqual(try library.vault.listTextCredentials(), [])
        XCTAssertEqual(try record(library, item)?.payload.deleted, true)
        XCTAssertEqual(try library.vault.syncTombstonesOwed(), [item])

        let removed = try macs.item("C", item, ["B": 1, "C": 1], content: Macs.credential("SYNTHETIC-KEPT"))
        try await macs.remove("C", by: "A")
        XCTAssertEqual(try apply(library, macs, removed), [.held])
        XCTAssertEqual(try record(library, item)?.payload.permission?.holds, [removed.version.digest.rawValue],
                       "the kept mapping records the hold")
        try library.vault.addSyncRestriction(.withdrawn(source: removed.version.digest.rawValue), credentialIDs: [kept])
        XCTAssertTrue(try record(library, item)?.payload.permission?.contains(.withdrawn) == true)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", item, ["B": 3], content: nil)), [.applied],
                       "a tombstone recreates nothing")
    }

    /// The #455 residual: a recompute after a conflict is replaced keeps this Mac's unsent recycle.
    func testARecomputeKeepsThisMacsUnsentRecycle() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-RECYCLED")
        try library.vault.deleteTextCredential(id: id, using: .allow)
        let item = remote.version.itemID
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential(
            "SYNTHETIC-RECYCLED", value: "synthetic-two"))), [.conflict])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 3], content: Macs.credential(
            "SYNTHETIC-RECYCLED", value: "synthetic-three"))), [.conflict])
        XCTAssertEqual(try record(library, item)?.payload.conflicts?.count, 1, "the newer side replaced the older")
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id], "still recycled here")
    }

    /// Explicit Hide: a remote version that applies without Hidden gets Hidden published over it.
    func testAHideIntentIsPublishedOverARemoteVersionWithoutHidden() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-HIDE")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hidden = try XCTUnwrap(try build(library, macs).first)
        let over = try macs.item("B", remote.version.itemID, ["B": 2, "Here": 1], content: Macs.credential(
            "SYNTHETIC-HIDE", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, over), [.applied])
        XCTAssertEqual(try library.row(id), .hidden, "the outstanding Hide keeps the row Hidden")

        let republished = try XCTUnwrap(try build(library, macs).first)
        XCTAssertNotEqual(republished.digest, hidden.digest)
        XCTAssertEqual(republished.vector.compare(over.version.vector), .dominates)
        XCTAssertEqual(try object(republished.content).permission, .hidden)
        try confirm(library, [republished])
        XCTAssertEqual(try library.state(id), SyncPermissionState(base: .hidden, synced: .hidden), "fulfilled")
        XCTAssertEqual(try build(library, macs), [])
    }
}
