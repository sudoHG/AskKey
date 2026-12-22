import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The Vault apply core (credential-sync spec → Receiving, steps 4 and 6 for items): real
/// signed versions from software Macs, applied to a temporary library. Every check reads what
/// the stored rows, the Broker's own authorization, reveal and the event list show.
final class SyncApplyTests: SyncApplyTestCase {
    private let item = SyncApplyMacs.id("item")
    private typealias Macs = SyncApplyMacs

    func testAVersionFromAnotherMacCreatesItsCredentialByThePermissionTable() async throws {
        for (allowRemote, carried, row) in [(true, CredentialPermission.allowed, CredentialPermission.allowed),
                                            (false, .allowed, .ask), (false, .hidden, .hidden)] {
            let (library, macs) = try await makeSyncLibrary(allowRemote: allowRemote)
            let name = "SYNTHETIC-NEW"
            let version = try macs.item("B", item, ["B": 1], content: Macs.credential(name, permission: carried))
            XCTAssertEqual(try apply(library, macs, version), [.applied])

            let id = try credentialID(library, item)
            XCTAssertEqual(try library.row(id), row, "\(allowRemote) \(carried)")
            XCTAssertEqual(try library.state(id), SyncPermissionState(base: row, synced: carried))
            XCTAssertEqual(try agent(library, named: name), row == .allowed ? .allowed : row == .ask ? .approval : .unavailable)
            XCTAssertEqual(try value(library, id), "synthetic-value")
            XCTAssertEqual(try record(library, item)?.payload.applied?.bytes, version.version.bytes)
            let event = try XCTUnwrap(try events(library).first)
            XCTAssertEqual(event.credentialID, id)
            XCTAssertEqual(event.changes, .created)
            XCTAssertEqual(event.writerDevice, try macs.identity("B").deviceID.rawValue)
        }
    }

    func testADominatingVersionAppliesItsContentAndKeepsTheFallbackFromAnotherAdmission() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let first = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-RULE", permission: .allowed))
        try apply(library, macs, first)
        let id = try credentialID(library, item)
        let second = try macs.item("C", item, ["B": 1, "C": 1],
                                   content: Macs.credential("SYNTHETIC-RULE", value: "second", permission: .hidden))
        XCTAssertEqual(try apply(library, macs, second), [.applied])
        XCTAssertEqual(try value(library, id), "second")
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try record(library, item)?.payload.fallback?.bytes, first.version.bytes)

        // The replaced version came from the same admission: the earlier fallback stays.
        let third = try macs.item("C", item, ["B": 1, "C": 2], content: Macs.credential("SYNTHETIC-RENAMED"))
        XCTAssertEqual(try apply(library, macs, third), [.applied])
        XCTAssertEqual(try record(library, item)?.payload.fallback?.bytes, first.version.bytes)
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-RENAMED"), .approval, "the rename applies")
        let fourth = try macs.item("B", item, ["B": 2, "C": 2], content: Macs.credential("SYNTHETIC-RENAMED"))
        XCTAssertEqual(try apply(library, macs, fourth), [.applied])
        XCTAssertEqual(try record(library, item)?.payload.fallback?.bytes, third.version.bytes)
        XCTAssertEqual(try library.boundRecords().map(\.credentialID), [id], "one credential throughout")
        let changes = try events(library).map(\.changes)
        XCTAssertEqual(changes.count, 4)
        XCTAssertTrue(changes[2].isSuperset(of: [.updated, .permission]), "the Hide is marked")
    }

    func testCoveredArrivalsAreIgnoredWhateverTheirWriterAndNeverHeld() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let older = try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-COVERED", value: "older"))
        let newer = try macs.item("B", item, ["B": 1, "C": 1], content: Macs.credential("SYNTHETIC-COVERED"))
        try apply(library, macs, newer)
        try await macs.remove("C", by: "A")
        XCTAssertEqual(try apply(library, macs, older), [.ignored], "dominated by this Mac's version, so never held")
        XCTAssertEqual(try library.vault.syncHeldDigests(), [])
        XCTAssertEqual(try value(library, credentialID(library, item)), "synthetic-value")
        XCTAssertEqual(try apply(library, macs, newer), [.ignored], "the same digest under the same wrap")
    }

    func testTheAppliedVersionsDigestOnlyRefreshesItsWrapping() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let version = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-WRAP"))
        try apply(library, macs, version)
        let id = try credentialID(library, item)
        let tag = library.vault.currentRowTag(id)
        let eventCount = try events(library).count

        let rewrapped = SyncInboundItem(version: version.version, wrapEpoch: 2, systemFields: Data("fields".utf8))
        XCTAssertEqual(try apply(library, macs, rewrapped), [.wrapRefreshed])
        let applied = try XCTUnwrap(try record(library, item)?.payload.applied)
        XCTAssertEqual(applied.wrapEpoch, 2)
        XCTAssertEqual(applied.systemFields, Data("fields".utf8))
        XCTAssertEqual(try apply(library, macs, rewrapped), [.ignored])
        XCTAssertEqual(try apply(library, macs, version), [.olderWrap], "an older wrap needs repair")
        XCTAssertEqual(try record(library, item)?.payload.applied?.wrapEpoch, 2)
        XCTAssertEqual(library.vault.currentRowTag(id), tag, "the credential never changes")
        XCTAssertEqual(try events(library).count, eventCount)
    }

    func testAFrozenMacAppliesOnlyTheRestrictionsOfADominatingVersion() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", item, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-FROZEN", permission: .allowed)))
        let id = try credentialID(library, item)
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        let hidden = try macs.item("B", item, ["B": 2], content: Macs.credential(
            "SYNTHETIC-FROZEN", value: "held", permission: .hidden, expiresAt: expiry))
        XCTAssertEqual(try apply(library, macs, hidden, frozen: true), [.restricted])
        XCTAssertEqual(try library.row(id), .hidden)
        XCTAssertEqual(try library.state(id).base, .hidden, "a restriction lowers the base")
        XCTAssertEqual(try stored(library, id).expiresAt, sharedDateFormatter.string(from: expiry))
        XCTAssertEqual(try value(library, id), "synthetic-value", "the content waits for the thaw")
        XCTAssertNotEqual(try record(library, item)?.payload.applied?.bytes, hidden.version.bytes)

        XCTAssertEqual(try apply(library, macs, hidden), [.applied])
        XCTAssertEqual(try value(library, id), "held")
    }

    func testAVersionWhoseNameAnotherCredentialHoldsIsNotApplied() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let local = try library.create("SYNTHETIC-TAKEN", .allowed)
        let arrival = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-TAKEN", value: "remote"))
        XCTAssertEqual(try apply(library, macs, arrival), [.collision])
        XCTAssertNil(try record(library, item))
        XCTAssertEqual(try value(library, local), "synthetic-SYNTHETIC-TAKEN")
        XCTAssertEqual(try library.row(local), .allowed)
    }

    func testRecordsThatDoNotVerifyOrValidateAreSetAsideAndWriteNothing() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let good = try Macs.credential("SYNTHETIC-ASIDE")
        var extraKey = try XCTUnwrap(try JSONSerialization.jsonObject(with: good) as? [String: Any])
        extraKey["extra"] = true
        let group = SyncApplyMacs.id("group")
        let arrivals: [(String, SyncInboundItem)] = [
            ("another library", try macs.item("B", item, ["B": 1], content: good, library: .random())),
            ("another Mac's admission", try macs.item("B", item, ["B": 1], content: good,
                                                      admission: try XCTUnwrap(macs.admissions["C"]))),
            ("first epoch above the wrap", try macs.item("B", item, ["B": 1], content: good, firstEpoch: 2)),
            ("a denied mapping", try macs.item("B", item, ["B": 1],
                                               content: Macs.credential("SYNTHETIC-ASIDE", mapping: "DYLD_INSERT_LIBRARIES"))),
            ("an unknown key", try macs.item("B", item, ["B": 1], content: JSONSerialization.data(withJSONObject: extraKey))),
            ("a group name not in display form", try macs.item("B", item, ["B": 1],
                                                               content: Macs.credential("SYNTHETIC-ASIDE", group: " Work"))),
            ("a group object with another key", try macs.item("B", group, ["B": 1], kind: .group,
                                                              content: Data(#"{"name":"Work","present":true,"x":1}"#.utf8))),
        ]
        for (name, arrival) in arrivals {
            XCTAssertEqual(try apply(library, macs, arrival), [.setAside], name)
            XCTAssertEqual(try apply(library, macs, arrival, frozen: true), [.setAside], "\(name), frozen")
        }
        XCTAssertEqual(try library.boundRecords(), [])
        XCTAssertNil(try record(library, group))
        XCTAssertEqual(try events(library), [])
        // A valid group version applies by the group rules.
        XCTAssertEqual(try apply(library, macs, try macs.item("B", group, ["B": 1], kind: .group,
                                                               content: Data(#"{"name":"Work","present":true}"#.utf8))),
                       [.applied])
    }

    func testANewerContentFormatIsHeldUnappliedAndALeaversUnnamedVersionStaysStaged() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let newer = try macs.item("B", item, ["B": 1], content: Data("future".utf8), contentFormat: 2)
        XCTAssertEqual(try apply(library, macs, newer), [.newer])
        XCTAssertNil(try record(library, item), "nothing applies")
        XCTAssertNotNil(try library.store.readSyncTables { try $0.heldArrival(itemID: item, digest: newer.version.digest) })
        XCTAssertEqual(try library.vault.syncHeldDigests(), [], "a newer format is no exclusion")
        XCTAssertEqual(try apply(library, macs, newer), [.newer], "held once, as it was held")

        let other = SyncApplyMacs.id("leaver item")
        let leaving = try macs.item("C", other, ["C": 1], content: Macs.credential("SYNTHETIC-LEAVER"))
        try await macs.leave("C")
        XCTAssertEqual(try apply(library, macs, leaving), [.staged])
        XCTAssertNil(try record(library, other))
    }

    func testRemoteRecycleRestoreAndTombstoneKeepTheLocalRecycleClock() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-BIN")))
        let id = try credentialID(library, item)
        let clock = { try library.store.readSyncTables { try $0.recycleClock(credentialID: id) } }
        let recycledAt = Date(timeIntervalSince1970: 1_700_000_000)
        let start = Date()
        try apply(library, macs, try macs.item("B", item, ["B": 2],
                                               content: Macs.credential("SYNTHETIC-BIN", deletedAt: recycledAt)))
        XCTAssertEqual(try stored(library, id).deletedAt, sharedDateFormatter.string(from: recycledAt))
        let started = try XCTUnwrap(try clock())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sharedDateFormatter.date(from: started)),
                                    start.addingTimeInterval(-1), "the clock starts now, not at the remote time")
        XCTAssertTrue(try events(library)[0].changes.contains(.recycled))

        try apply(library, macs, try macs.item("C", item, ["B": 2, "C": 1], content: Macs.credential(
            "SYNTHETIC-BIN", deletedAt: Date(timeIntervalSince1970: 1_750_000_000))))
        XCTAssertEqual(try stored(library, id).deletedAt, sharedDateFormatter.string(from: recycledAt))
        XCTAssertEqual(try clock(), started, "an apply in the bin never moves the clock")

        try apply(library, macs, try macs.item("B", item, ["B": 3, "C": 1], content: Macs.credential("SYNTHETIC-BIN")))
        XCTAssertNil(try stored(library, id).deletedAt)
        XCTAssertNil(try clock(), "a remote restore ends the clock")
        XCTAssertTrue(try events(library)[0].changes.contains(.restored))

        XCTAssertEqual(try apply(library, macs, try macs.item("B", item, ["B": 4, "C": 1], content: nil)), [.applied])
        XCTAssertNotNil(try stored(library, id).deletedAt, "a tombstone moves the credential to the Recycle Bin")
        XCTAssertNotNil(try clock())
        XCTAssertTrue(try events(library)[0].changes.isSuperset(of: [.deleted, .recycled]))
        XCTAssertEqual(try agent(library, named: "SYNTHETIC-BIN"), .unavailable)
    }

    func testApplyingRevalidatesTheChangedCredentialAndNeverLiftsAPause() async throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let macs = try SyncApplyMacs(libraryID: library.libraryID)
        try await macs.found("A", adding: ["B"])
        try library.vault.saveSyncAllowRemote(true, libraryID: library.libraryID)
        try apply(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-PENDING")))
        let id = try credentialID(library, item)
        let unrelated = try library.create("SYNTHETIC-UNRELATED", .ask)
        let pending = try library.pendingApproval(id, "synthetic-pending")
        let other = try library.pendingApproval(unrelated, "synthetic-other")
        let notified = expectation(forNotification: .askKeyCredentialSnapshotDidChange, object: nil)

        XCTAssertEqual(try apply(library, macs, try macs.item("B", item, ["B": 1],
                                                              content: Macs.credential("SYNTHETIC-PENDING"))), [.ignored])
        XCTAssertEqual(try library.status(pending), .pending, "an arrival that changes nothing revalidates nothing")
        try apply(library, macs, try macs.item("B", item, ["B": 2],
                                               content: Macs.credential("SYNTHETIC-PENDING", value: "changed")))
        await fulfillment(of: [notified], timeout: 5)
        XCTAssertEqual(try library.status(pending), .cancelled)
        XCTAssertEqual(try library.status(other), .pending)

        try library.vault.pauseAgentAccess(using: .allow)
        try apply(library, macs, try macs.item("B", item, ["B": 3], content: Macs.credential("SYNTHETIC-PENDING")))
        XCTAssertTrue(try library.vault.isAgentAccessPaused(), "a background change never lifts a pause")
    }

    func testEventsAreKeptForNinetyDays() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let version = try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-EVENTS"))
        let now = Date()
        try library.store.writeSyncTables { tables in
            try tables.appendEvent(SyncEvent(appliedAt: now.addingTimeInterval(-SyncEvent.retention - 60),
                                             version: version.version, credentialID: "old", changes: .updated))
            try tables.appendEvent(SyncEvent(appliedAt: now.addingTimeInterval(-SyncEvent.retention + 3_600),
                                             version: version.version, credentialID: "recent", changes: .updated))
        }
        XCTAssertEqual(try events(library).map(\.credentialID), ["recent"], "an old event is no longer shown")
        try apply(library, macs, version)
        let id = try credentialID(library, item)
        XCTAssertEqual(try events(library).map(\.credentialID), [id, "recent"])
        let stored = try library.store.readSyncTables { try $0.rows(.events).count }
        XCTAssertEqual(stored, 2, "the apply's write dropped the expired event")
    }
}
