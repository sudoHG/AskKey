import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import XCTest
@testable import AskKeyVault

/// Name ownership across a fetch, collisions and rename cycles (credential-sync spec →
/// Receiving, steps 5 to 7; Conflicts → Name collisions): real signed versions from software
/// Macs applied to a temporary library, checked through the Broker's own authorization, reveal,
/// the catalog, the stored rows and the event list.
final class SyncNameOwnershipTests: SyncApplyTestCase {
    private typealias Macs = SyncApplyMacs
    private let mine = SyncApplyMacs.id("mine")
    private let other = SyncApplyMacs.id("other")

    func testAnArrivalWhoseNameAnotherCredentialHoldsIsHeldWithItsRestrictionsUntilTheNameIsFree() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", mine, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-MINE", permission: .allowed)))
        let id = try credentialID(library, mine)
        let holder = try library.create("SYNTHETIC-THEIRS", .allowed)
        let renamed = try macs.item("B", mine, ["B": 2], content: Macs.credential(
            "SYNTHETIC-THEIRS", value: "renamed", permission: .ask, expiresAt: Date(timeIntervalSince1970: 1_900_000_000)))

        XCTAssertEqual(try apply(library, macs, renamed), [.collision])
        XCTAssertEqual(try value(library, id), "synthetic-value", "the content is held out of the library")
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-MINE"), .approval, "the arrival's Ask applies at once")
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: Date(timeIntervalSince1970: 1_900_000_000)))
        XCTAssertEqual(try library.state(id).base, .allowed, "a collision is a reason, not a new base")
        XCTAssertTrue(try library.state(id).contains(.collision))
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-THEIRS"), .allowed, "this Mac keeps its own credential")
        XCTAssertEqual(try value(library, holder), "synthetic-SYNTHETIC-THEIRS")
        XCTAssertEqual(try held(library, mine, renamed)?.reason, .collision)
        XCTAssertTrue(try events(library)[0].changes.contains(.collision))
        assertRefused(_ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-MINE", value: "edit",
                                                                                permission: .allowed), using: .allow),
                      "a local edit waits for the person's choice")

        let eventCount = try events(library).count
        XCTAssertEqual(try apply(library, macs, renamed), [.collision], "the same arrival again")
        XCTAssertEqual(try retry(library, macs), [.collision], "the name is still taken")
        XCTAssertEqual(try retry(library, macs, frozen: true), [.collision], "a freeze keeps it held")
        XCTAssertEqual(try events(library).count, eventCount, "nothing changed")

        _ = try library.vault.updateTextCredential(id: holder, .init(name: "SYNTHETIC-ELSEWHERE", value: "kept",
                                                                     permission: .allowed), using: .allow)
        XCTAssertEqual(try retry(library, macs), [.applied])
        XCTAssertEqual(try value(library, id), "renamed")
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-THEIRS"), .approval)
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-MINE"), .unavailable)
        XCTAssertFalse(try library.state(id).contains(.collision))
        XCTAssertNil(try held(library, mine, renamed))
        XCTAssertEqual(try retry(library, macs), [])
    }

    func testARecycledCredentialHoldsItsNameAndANewItemWaitsOutsideTheLibrary() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let recycled = try library.create("SYNTHETIC-BIN", .allowed)
        try library.vault.deleteTextCredential(id: recycled, using: .allow)
        let arrival = try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-BIN", value: "remote"))

        XCTAssertEqual(try apply(library, macs, arrival), [.collision])
        XCTAssertNil(try record(library, other), "no credential and no binding")
        XCTAssertEqual(try held(library, other, arrival)?.reason, .collision)
        XCTAssertEqual(try library.vault.brokerCredentialCatalog().map(\.name), [])
        XCTAssertEqual(try events(library), [])

        try library.vault.permanentlyDeleteRecycledTextCredential(id: recycled, using: .allow)
        XCTAssertEqual(try retry(library, macs), [.applied])
        XCTAssertEqual(try value(library, credentialID(library, other)), "remote")
        XCTAssertEqual(try library.vault.brokerCredentialCatalog().map(\.name), ["SYNTHETIC-BIN"])
    }

    func testArrivalsSharingAFreeNameGoToTheLowerRecordNameInEitherOrder() async throws {
        // The raw bytes order these the other way round from their record names.
        let byBytes = try XCTUnwrap(SyncID(rawValue: Data(repeating: 0x00, count: 16)))
        let byName = try XCTUnwrap(SyncID(rawValue: Data(repeating: 0xF8, count: 16)))
        XCTAssertLessThan(byBytes, byName)
        XCTAssertLessThan(SyncRecordName.item(byName).text, SyncRecordName.item(byBytes).text)
        for reversed in [false, true] {
            let (library, macs) = try await makeSyncLibrary()
            let low = try macs.item("B", byName, ["B": 1], content: Macs.credential("SYNTHETIC-SHARED", value: "winner"))
            let high = try macs.item("C", byBytes, ["C": 1], content: Macs.credential("synthetic-shared", value: "held"))
            let outcomes = try library.vault.applySyncItems(reversed ? [high, low] : [low, high], context: macs.context())
            XCTAssertEqual(outcomes, reversed ? [.collision, .applied] : [.applied, .collision])
            XCTAssertEqual(try value(library, credentialID(library, byName)), "winner")
            XCTAssertNil(try record(library, byBytes))
            XCTAssertEqual(try held(library, byBytes, high)?.reason, .collision)
            XCTAssertEqual(try retry(library, macs), [.collision], "the winner keeps the name")
        }
    }

    func testRenamesThatFormACycleApplyInOneFetch() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let third = SyncApplyMacs.id("third")
        for (item, name) in [(mine, "SYNTHETIC-ONE"), (other, "SYNTHETIC-TWO"), (third, "SYNTHETIC-THREE")] {
            try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential(name, value: name)))
        }
        let ids = try [mine, other, third].map { try credentialID(library, $0) }
        let rotated = try [(mine, "SYNTHETIC-TWO"), (other, "SYNTHETIC-THREE"), (third, "SYNTHETIC-ONE")].map {
            try macs.item("C", $0.0, ["B": 1, "C": 1], content: Macs.credential($0.1, value: "\($0.1) renamed"))
        }
        XCTAssertEqual(try library.vault.applySyncItems(rotated, context: macs.context()), [.applied, .applied, .applied])
        XCTAssertEqual(try names(library), ["SYNTHETIC-ONE": ids[2], "SYNTHETIC-THREE": ids[1], "SYNTHETIC-TWO": ids[0]])
        XCTAssertEqual(try value(library, ids[0]), "SYNTHETIC-TWO renamed")
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.held).count }, 0)
        XCTAssertEqual(try events(library).prefix(3).map { $0.changes.contains(.updated) }, [true, true, true])

        // A swap of two names, the other way round, and a chain that frees a name first.
        let swap = try [(mine, "SYNTHETIC-ONE"), (third, "SYNTHETIC-TWO")].map {
            try macs.item("C", $0.0, ["B": 1, "C": 2], content: Macs.credential($0.1))
        }
        XCTAssertEqual(try library.vault.applySyncItems(swap, context: macs.context()), [.applied, .applied])
        XCTAssertEqual(try names(library), ["SYNTHETIC-ONE": ids[0], "SYNTHETIC-THREE": ids[1], "SYNTHETIC-TWO": ids[2]])
    }

    func testARenameAppliesAfterTheRenameThatFreesItsNameInEitherOrder() async throws {
        for reversed in [false, true] {
            let (library, macs) = try await makeSyncLibrary()
            try apply(library, macs, try macs.item("B", mine, ["B": 1], content: Macs.credential("SYNTHETIC-A")))
            try apply(library, macs, try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-B")))
            let first = try macs.item("C", mine, ["B": 1, "C": 1], content: Macs.credential("SYNTHETIC-B"))
            let second = try macs.item("C", other, ["B": 1, "C": 1], content: Macs.credential("SYNTHETIC-C"))
            let outcomes = try library.vault.applySyncItems(reversed ? [second, first] : [first, second],
                                                            context: macs.context())
            XCTAssertEqual(outcomes, [.applied, .applied])
            XCTAssertEqual(try names(library), ["SYNTHETIC-B": try credentialID(library, mine),
                                                "SYNTHETIC-C": try credentialID(library, other)])
        }
    }

    func testANewerVersionReplacesOrClosesAnOpenCollision() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", mine, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-MINE", permission: .allowed)))
        let id = try credentialID(library, mine)
        try library.create("SYNTHETIC-TAKEN", .ask)
        let asking = try macs.item("B", mine, ["B": 2], content: Macs.credential("SYNTHETIC-TAKEN", permission: .ask))
        let hiding = try macs.item("B", mine, ["B": 3], content: Macs.credential("SYNTHETIC-TAKEN", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, asking, hiding), [.collision, .collision])
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertNil(try held(library, mine, asking), "the newer collision replaced it")
        XCTAssertEqual(try apply(library, macs, asking), [.ignored], "an open collision dominates it")
        XCTAssertEqual(try library.state(id).reasons.filter { $0.kind == .collision }.count, 1)

        let back = try macs.item("B", mine, ["B": 4], content: Macs.credential("SYNTHETIC-FREE", value: "back",
                                                                                permission: .allowed))
        XCTAssertEqual(try apply(library, macs, back), [.applied])
        XCTAssertEqual(try library.row(id), .allowed, "the version that closes it decides")
        XCTAssertFalse(try library.state(id).contains(.collision))
        XCTAssertNil(try held(library, mine, hiding))
        XCTAssertEqual(try value(library, id), "back")
        XCTAssertEqual(try apply(library, macs, hiding), [.ignored], "covered by the applied version")
        XCTAssertEqual(try retry(library, macs), [])
    }

    func testACollisionThatBecomesAConflictLeavesNoCollisionAndKeepsItsRecycleClock() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeSyncLibrary(now: clock.now)
        try apply(library, macs, try macs.item("B", mine, ["B": 1], content: Macs.credential("SYNTHETIC-MINE")))
        let id = try credentialID(library, mine)
        try library.create("SYNTHETIC-TAKEN", .ask)
        let recycledAt = sharedDateFormatter.string(from: clock.now())
        let held = try macs.item("B", mine, ["B": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN", deletedAt: Date(timeIntervalSince1970: 1_800_000_050)))
        XCTAssertEqual(try apply(library, macs, held), [.collision])
        XCTAssertEqual(try clockRow(library, id), recycledAt)

        try advance(clock, library, by: 24 * 60 * 60)
        let concurrent = try macs.item("C", mine, ["B": 1, "C": 1],
                                       content: Macs.credential("SYNTHETIC-FREE", value: "concurrent"))
        XCTAssertEqual(try apply(library, macs, concurrent), [.applied])
        XCTAssertEqual(try clockRow(library, id), recycledAt, "the open collision keeps the row in the bin")

        try advance(clock, library, by: 24 * 60 * 60)
        XCTAssertEqual(try retry(library, macs), [.conflict])
        XCTAssertFalse(try library.state(id).contains(.collision))
        XCTAssertTrue(try library.state(id).contains(.conflict))
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.held).count }, 0)
        XCTAssertEqual(try clockRow(library, id), recycledAt, "the recycle episode goes on")

        let resolution = try macs.item("A", mine, ["A": 1, "B": 2, "C": 1],
                                       resolves: [held.version.digest, concurrent.version.digest],
                                       content: Macs.credential("SYNTHETIC-FREE", value: "resolved"))
        XCTAssertEqual(try apply(library, macs, resolution), [.applied])
        XCTAssertEqual(try library.state(id).reasons, [])
        XCTAssertNil(try clockRow(library, id))
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-FREE", value: "edited",
                                                                 permission: .ask), using: .allow)
        XCTAssertEqual(try value(library, id), "edited")
    }

    func testReplacingACollisionTakesItsRecycleAndExpiryOutOfTheRow() async throws {
        let clock = ManualDeviceClock()
        let (library, macs) = try await makeSyncLibrary(now: clock.now)
        try apply(library, macs, try macs.item("B", mine, ["B": 1], content: Macs.credential("SYNTHETIC-MINE")))
        let id = try credentialID(library, mine)
        try library.create("SYNTHETIC-TAKEN", .ask)
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", mine, ["B": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN", expiresAt: expiry, deletedAt: Date(timeIntervalSince1970: 1_800_000_050)))), [.collision])
        XCTAssertNotNil(try stored(library, id).deletedAt)

        try advance(clock, library, by: 24 * 60 * 60)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", mine, ["B": 3],
                                                               content: Macs.credential("SYNTHETIC-TAKEN"))), [.collision])
        XCTAssertNil(try stored(library, id).deletedAt, "no open version recycles it")
        XCTAssertNil(try stored(library, id).expiresAt)
        XCTAssertNil(try clockRow(library, id))
        XCTAssertEqual(try library.state(id).reasons.filter { $0.kind == .collision }.count, 1)

        try advance(clock, library, by: 24 * 60 * 60)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", mine, ["B": 4], content: Macs.credential(
            "SYNTHETIC-FREE", deletedAt: Date(timeIntervalSince1970: 1_800_000_050)))), [.applied])
        XCTAssertEqual(try clockRow(library, id), sharedDateFormatter.string(from: clock.now()),
                       "a later recycle starts its own episode")

        // A tombstone that closes a collision leaves the closed version's expiry behind.
        try apply(library, macs, try macs.item("B", other, ["B": 1], content: Macs.credential("SYNTHETIC-OTHER")))
        let otherID = try credentialID(library, other)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", other, ["B": 2], content: Macs.credential(
            "SYNTHETIC-TAKEN", expiresAt: expiry))), [.collision])
        XCTAssertNotNil(try stored(library, otherID).expiresAt)
        XCTAssertEqual(try apply(library, macs, try macs.item("B", other, ["B": 3], content: nil)), [.applied])
        XCTAssertNil(try stored(library, otherID).expiresAt)
        try library.vault.restoreRecycledTextCredential(id: otherID, using: .allow)
        XCTAssertNil(try stored(library, otherID).expiresAt)
        XCTAssertNil(try stored(library, otherID).deletedAt)
    }

    func testRepeatedClaimsOfOneItemFollowItsOwnershipInEveryOrder() async throws {
        // `low` has the lower record name, though its bytes order it last.
        let low = try XCTUnwrap(SyncID(rawValue: Data(repeating: 0xF8, count: 16)))
        let high = try XCTUnwrap(SyncID(rawValue: Data(repeating: 0x00, count: 16)))
        typealias Batch = (order: [String], outcomes: [SyncApplyOutcome], held: String)
        let batches: [Batch] = [
            (["H1", "L1", "H1"], [.collision, .applied, .collision], "H1"),
            (["H1", "H1", "L1"], [.collision, .collision, .applied], "H1"),
            (["L1", "H1", "H1"], [.applied, .collision, .collision], "H1"),
            (["H1", "L1", "H2"], [.collision, .applied, .collision], "H2"),
            (["H2", "L1", "H1"], [.collision, .applied, .ignored], "H2"),
        ]
        for batch in batches {
            let (library, macs) = try await makeSyncLibrary()
            let versions = [
                "L1": try macs.item("C", low, ["C": 1], content: Macs.credential("SYNTHETIC-SHARED", value: "low")),
                "H1": try macs.item("B", high, ["B": 1], content: Macs.credential("synthetic-shared", value: "high")),
                "H2": try macs.item("B", high, ["B": 2], content: Macs.credential("Synthetic-Shared", value: "higher")),
            ]
            let outcomes = try library.vault.applySyncItems(batch.order.compactMap { versions[$0] }, context: macs.context())
            XCTAssertEqual(outcomes, batch.outcomes, "\(batch.order)")
            XCTAssertEqual(try value(library, credentialID(library, low)), "low", "\(batch.order)")
            XCTAssertNil(try record(library, high), "\(batch.order)")
            let held = try library.store.readSyncTables { try $0.collisions(on: high) }.map(\.bytes)
            XCTAssertEqual(held, [try XCTUnwrap(versions[batch.held]).version.bytes], "\(batch.order)")
        }

        // An earlier claim to a name another item won is held, though the item's newest claim wins
        // another name.
        let (library, macs) = try await makeSyncLibrary()
        let outcomes = try library.vault.applySyncItems([
            try macs.item("B", high, ["B": 1], content: Macs.credential("SYNTHETIC-SHARED", value: "high")),
            try macs.item("C", low, ["C": 1], content: Macs.credential("SYNTHETIC-SHARED", value: "low")),
            try macs.item("B", high, ["B": 2], content: Macs.credential("SYNTHETIC-HIGH", value: "renamed")),
        ], context: macs.context())
        XCTAssertEqual(outcomes, [.collision, .applied, .applied])
        XCTAssertEqual(try names(library), ["SYNTHETIC-SHARED": try credentialID(library, low),
                                            "SYNTHETIC-HIGH": try credentialID(library, high)])
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.held).count }, 0)
    }

    func testAReplayThatAHeldCollisionDominatesIsIgnoredOnceItsNameIsFree() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", mine, ["B": 1], content: Macs.credential("SYNTHETIC-MINE")))
        let id = try credentialID(library, mine)
        let first = try library.create("SYNTHETIC-A", .ask)
        try library.create("SYNTHETIC-B", .ask)
        let older = try macs.item("B", mine, ["B": 2], content: Macs.credential("SYNTHETIC-A", value: "older"))
        let newer = try macs.item("B", mine, ["B": 3], content: Macs.credential("SYNTHETIC-B", value: "newer"))
        XCTAssertEqual(try apply(library, macs, older, newer), [.collision, .collision])
        _ = try library.vault.updateTextCredential(id: first, .init(name: "SYNTHETIC-ELSEWHERE", value: "kept",
                                                                    permission: .ask), using: .allow)
        XCTAssertEqual(try apply(library, macs, older), [.ignored])
        XCTAssertEqual(try value(library, id), "synthetic-value")
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-MINE"), .approval)
        XCTAssertEqual(try retry(library, macs), [.collision], "the newer version still waits for its name")
    }

    // MARK: Helpers

    private func held(_ library: SyncPermissionLibrary, _ itemID: SyncID,
                      _ arrival: SyncInboundItem) throws -> (reason: SyncHeldReason, arrival: SyncHeldArrival)? {
        try library.store.readSyncTables { try $0.heldArrival(itemID: itemID, digest: arrival.version.digest) }
    }

    private func retry(_ library: SyncPermissionLibrary, _ macs: SyncApplyMacs,
                       frozen: Bool = false) throws -> [SyncApplyOutcome] {
        try library.vault.retrySyncCollisions(context: macs.context(frozen: frozen))
    }

    /// Each active credential's name and ID, as the App lists them.
    private func names(_ library: SyncPermissionLibrary) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try library.vault.listTextCredentials().map { ($0.name, $0.id) })
    }
}
