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
        // The conflict on the first item built its branch in the same pass, with a counter of its own.
        let after = try macs.item("B", built.itemID, ["B": 2, "Here": built.vector.counter(for: try here(macs))],
                                  content: Macs.credential("SYNTHETIC-BUILT", value: "synthetic-after"))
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

        // With no intent, a dominating version has its own outcome, which the receiver drops (#459 Fable R1-8a); the
        // mapping keeps its state and holds.
        let (library, macs) = try await makeSyncLibrary()
        let item = Macs.id("gone")
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-KEPT")))
        let kept = try credentialID(library, item)
        try library.vault.deleteTextCredential(id: kept, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: kept, using: .allow)
        let dominating = try macs.item("B", item, ["B": 2], content: Macs.credential("SYNTHETIC-KEPT"))
        XCTAssertEqual(try apply(library, macs, dominating), [.deletedHere])
        XCTAssertEqual(try library.vault.listTextCredentials(), [])
        XCTAssertEqual(try record(library, item)?.payload.applied?.version().vector.counter(for: macs.identity("B").deviceID), 1)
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

    /// Fable R1-7: an arrival concurrent with a built version awaiting confirmation is a conflict.
    func testAnArrivalConcurrentWithAnUnconfirmedBuiltVersionIsAConflict() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-IN-FLIGHT")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-IN-FLIGHT", value: "synthetic-local"),
                                                   using: .allow)
        XCTAssertEqual(try build(library, macs).count, 1)
        let concurrent = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(
            "SYNTHETIC-IN-FLIGHT", value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, concurrent), [.conflict])
        XCTAssertEqual(try value(library, id), "synthetic-local")
        XCTAssertEqual(try library.vault.syncBuiltVersions().count, 1, "still awaiting its confirmation")
    }

    /// Astra R1-3: a version that applies over this Mac's built version, whose confirmation was lost,
    /// retires it in the same transaction, so an idle build has nothing left to send.
    func testADominatingFetchRetiresASupersededBuiltVersion() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-LOST")
        try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
        XCTAssertEqual(try build(library, macs).count, 1)
        let dominating = try macs.item("B", remote.version.itemID, ["B": 2, "Here": 1], content: Macs.credential(
            "SYNTHETIC-LOST", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, dominating), [.applied])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
        try library.library.reopen()
        try library.vault.beginManagementSession(using: .allow)
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
    }

    /// Fable R1-7: a group arrival meets a pending group intent and then a built one.
    func testGroupArrivalsMeetPendingAndBuiltGroupIntents() async throws {
        let (library, macs) = try await makeMember()
        try library.vault.createCredentialGroup("SYNTHETIC-PENDING", using: .allow)
        let pending = try itemID(of: try XCTUnwrap(try intents(library).first))
        XCTAssertEqual(try receive(library, macs, try group(macs, "B", pending, ["B": 1], "SYNTHETIC-OTHER")), [.conflict])

        try library.vault.createCredentialGroup("SYNTHETIC-BUILT", using: .allow)
        let versions = try build(library, macs)
        // T8a: the conflicting group takes its automatic resolution, `present` true over both sides.
        let resolved = try XCTUnwrap(versions.first { $0.itemID == pending })
        XCTAssertEqual(try groupObject(resolved.content).name, "SYNTHETIC-PENDING")
        XCTAssertEqual(try groupObject(resolved.content).present, true)
        XCTAssertNil(try record(library, pending)?.payload.conflicts)
        let built = try XCTUnwrap(versions.first { $0.itemID != pending })
        XCTAssertEqual(try groupObject(built.content).name, "SYNTHETIC-BUILT")
        XCTAssertEqual(try receive(library, macs, try group(macs, "B", built.itemID, ["B": 1], "SYNTHETIC-THEIRS")),
                       [.conflict])
        let mine = built.vector.counter(for: try here(macs))
        XCTAssertEqual(try receive(library, macs, try group(macs, "B", built.itemID, ["B": 1, "Here": mine],
                                                            "SYNTHETIC-BUILT")), [.applied])
        XCTAssertEqual(try library.vault.syncBuiltVersions().map(\.bytes), [resolved.bytes],
                       "the applied version retired the built one")
    }

    /// Astra R1-4: a version in a newer content format, held unapplied, stops every build of its item
    /// and keeps the intent, for a credential and a group.
    func testANewerFormatHoldStopsEveryBuild() async throws {
        let (library, macs) = try await makeMember()
        let (remote, id) = try remoteCredential(library, macs, "SYNTHETIC-NEWER")
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-NEWER", value: "synthetic-local"),
                                                   using: .allow)
        try library.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
        try library.vault.deleteCredentialGroup("SYNTHETIC-GROUP", using: .allow)
        try library.vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        let team = try itemID(of: try XCTUnwrap(try intents(library).first { $0.kind == SyncItemKind.group.rawValue }))
        XCTAssertEqual(try receive(library, macs, try macs.item("B", remote.version.itemID, ["B": 2], content: Data("{}".utf8),
                                                                contentFormat: 2)), [.newer])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", team, ["B": 1], kind: .group, content: Data("{}".utf8),
                                                                contentFormat: 2)), [.newer])
        XCTAssertEqual(try build(library, macs), [])
        XCTAssertEqual(try build(library, macs, frozen: true), [])
        XCTAssertEqual(try intents(library).count, 2, "both intents stay")
    }

    /// Astra R2-3, decided in T8b: a group's pending intent no longer waits on an undecided hold from an ended
    /// admission; it is the waiting send of the group's automatic Discard, built with a covering vector.
    func testAGroupHoldFromARemovedMacIsDiscardedWithItsWaitingSend() async throws {
        let (library, macs) = try await makeMember()
        let team = Macs.id("team")
        try receive(library, macs, try group(macs, "B", team, ["B": 1], "SYNTHETIC-TEAM"))
        try library.vault.deleteCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        XCTAssertEqual(try groupObject(try XCTUnwrap(try intents(library).first).revision).present, false)
        let late = try group(macs, "B", team, ["B": 2], "SYNTHETIC-RENAMED")
        try await macs.remove("B", by: "A")
        XCTAssertEqual(try receive(library, macs, late), [.held])
        let built = try build(library, macs)
        XCTAssertEqual(built.count, 1)
        XCTAssertEqual(try groupObject(built.first?.content).name, "SYNTHETIC-TEAM")
        XCTAssertEqual(try groupObject(built.first?.content).present, false)
        XCTAssertEqual(built.first?.vector.compare(late.version.vector), .dominates, "a covering vector")
        XCTAssertEqual(try intents(library).count, 0)
        XCTAssertEqual(try receive(library, macs, late), [.ignored], "decided once")
    }

    /// Fable R1-2 and R1-7: an open hold, collision or local decision builds only a restriction; a
    /// conflict on the original builds this Mac's branch instead (T8a), which carries the Hide.
    func testOpenDecisionsBuildRestrictionsOnlyAndAConflictOnTheOriginalBuildsABranch() async throws {
        let (library, macs) = try await makeMember()
        let (collided, first) = try remoteCredential(library, macs, "SYNTHETIC-COLLIDED")
        let (conflicted, second) = try remoteCredential(library, macs, "SYNTHETIC-CONFLICTED")
        for id in [first, second] {
            _ = try library.vault.updateTextCredential(id: id, .init(name: id == first ? "SYNTHETIC-COLLIDED"
                                                                         : "SYNTHETIC-CONFLICTED", value: "synthetic-queued"),
                                                       using: .allow)
        }
        try library.vault.addSyncRestriction(.collision(source: Data("synthetic".utf8), cap: .ask), credentialIDs: [first])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", conflicted.version.itemID, ["B": 2],
                                                                content: Macs.credential("SYNTHETIC-CONFLICTED"))),
                       [.conflict])
        for id in [first, second] { try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow) }

        let built = try build(library, macs)
        XCTAssertEqual(built.first?.itemID, collided.version.itemID)
        let restriction = try object(built.first?.content)
        XCTAssertEqual(restriction.permission, .hidden)
        XCTAssertEqual(restriction.components.first?.value, .text("synthetic-value"), "never the queued content")
        let branch = try XCTUnwrap(built.last)
        XCTAssertEqual(branch.kind, .branch)
        XCTAssertEqual(branch.originID, conflicted.version.itemID)
        XCTAssertEqual(try object(branch.content).components.first?.value, .text("synthetic-queued"))
        XCTAssertEqual(try object(branch.content).permission, .hidden)
        XCTAssertEqual(try intents(library).count, 1, "the collided intent stays for its decision")
    }
}
