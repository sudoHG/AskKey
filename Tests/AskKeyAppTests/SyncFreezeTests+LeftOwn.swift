import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// This Mac's own versions from the branch that a choice left: the chosen side may never have had their epoch, or has
/// another key under that number, so they are written again (credential-sync spec → Freeze and branch choice → Choosing).
extension SyncFreezeTests {
    /// The version that C has of the credential, sent or not.
    private func own(_ itemID: SyncID, on mac: Mac) throws -> SyncItemVersion {
        try mac.vault.store.readSyncTables { try XCTUnwrap($0.ownVersion(XCTUnwrap($0.itemRecord(itemID)))) }
    }

    private func intents(_ mac: Mac) throws -> [SyncID] { try mac.vault.syncPendingIntents().map { try $0.item } }

    /// An edit, a Hide, a deletion, a group and a version that never reached CloudKit, from a branch with one epoch more and
    /// with three, are all on the other Mac after the Rotate, each written once.
    func testOwnVersionsAreWrittenAgain() async throws {
        for rotations in [1, 3] {
            try await startOver()
            let sides = try await sides(prepare: { macs in
                for (index, name) in ["EDIT", "HIDE", "GONE", "KEPT"].enumerated() {
                    self.insert(try await macs[0].item(Mac.id(name), [(macs[0], UInt64(index + 1))], "SYNTHETIC-\(name)", permission: .allowed))
                }
                for mac in macs { try await mac.coordinator.refresh() }
                // Written under the epoch that both sides have.
                try macs[2].change("SYNTHETIC-KEPT", to: "synthetic-first")
            }), (a, b, c) = (sides.a, sides.b, sides.c), added = try mac("D")
            for _ in 0..<rotations { try await b.rotate() }
            try await c.coordinator.refresh()
            try c.change("SYNTHETIC-EDIT", to: "synthetic-second")
            try c.set("SYNTHETIC-HIDE", .hidden)
            try c.delete("SYNTHETIC-GONE")
            try c.create("SYNTHETIC-OWN", permission: .allowed)
            try c.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
            try await c.sync()
            XCTAssertTrue(try c.isIdle)
            try c.create("SYNTHETIC-UNSENT")
            c.transport.failNext(.send, with: .networkUnavailable)
            try await c.send()
            c.clock.advance(by: 60)
            XCTAssertEqual(try c.vault.syncBuiltVersions().count, 1)

            let ofA = try await meet(sides) { try await $0.add(added) }
            let log = try await c.logged(isFresh: true)
            try await leave(sides, for: ofA)
            XCTAssertEqual(try intents(c).count, 6)
            XCTAssertEqual(try c.vault.syncPendingIntents().count { $0.revision != nil }, 2, "the group's, and the unsent change of content")
            XCTAssertFalse(try intents(c).contains(Mac.id("KEPT")))
            try await c.sync()
            XCTAssertTrue(try c.isIdle)
            XCTAssertEqual(log.items.flatMap { $0 }.count, 6)
            try await a.coordinator.refresh()
            try await choose(ofA, on: a)
            try await assertSame([a, c], [
                "SYNTHETIC-EDIT = synthetic-second, allowed", "SYNTHETIC-HIDE = synthetic-value, hidden",
                "SYNTHETIC-KEPT = synthetic-first, allowed", "SYNTHETIC-OWN = synthetic-value, allowed",
                "SYNTHETIC-UNSENT = synthetic-value, ask", "group SYNTHETIC-GROUP"
            ], "\(rotations) epochs")
            XCTAssertTrue(try a.credentials.contains("SYNTHETIC-GONE = synthetic-value, allowed (deleted)"))
            log.clear()
            try await c.relaunch()
            try await c.sync()
            XCTAssertEqual(try intents(c), [], "once")
        }
    }

    /// A version with a change over it is written with that change, and one in a conflict with the decision, which can be
    /// one that no person has to make. One that another Mac has replaced since is not written at all, and meets no conflict.
    func testAnOwnVersionIsNotWrittenTwice() async throws {
        let sides = try await sides(prepare: { macs in
            for (index, name) in ["PENDING", "CONFLICT", "REPLACED", "AGREED"].enumerated() {
                self.insert(try await macs[0].item(Mac.id(name), [(macs[0], UInt64(index + 1))], "SYNTHETIC-\(name)"))
            }
        }), (a, b, c) = (sides.a, sides.b, sides.c), added = try mac("D")
        try await b.rotate()
        try await c.coordinator.refresh()
        for name in ["PENDING", "CONFLICT", "REPLACED"] { try c.change("SYNTHETIC-\(name)", to: "synthetic-own") }
        try await c.sync()
        try c.change("SYNTHETIC-AGREED", to: "synthetic-own")
        c.transport.failNext(.send, with: .networkUnavailable)
        try await c.send()
        c.clock.advance(by: 60)
        let ofA = try await meet(sides) { try await $0.add(added) }
        try c.change("SYNTHETIC-PENDING", to: "synthetic-later")
        insert(try await a.item(Mac.id("CONFLICT"), [(a, 8)], "SYNTHETIC-CONFLICT", "synthetic-theirs"))
        insert(try await a.item(Mac.id("AGREED"), [(a, 10)], "SYNTHETIC-AGREED", "synthetic-own", permission: .hidden))
        let counter = try own(Mac.id("REPLACED"), on: c).vector.counter(for: c.identity.deviceID)
        insert(try await a.item(Mac.id("REPLACED"), [(a, 9), (c, counter)], "SYNTHETIC-REPLACED", "synthetic-newer"))
        try await c.coordinator.refresh()
        let log = try await c.logged(isFresh: true)
        try await leave(sides, for: ofA)
        XCTAssertEqual(try intents(c), [Mac.id("PENDING")])
        XCTAssertEqual(try c.vault.syncConflicts().map(\.itemID), [Mac.id("CONFLICT")])
        try await c.sync()
        XCTAssertEqual(log.items.flatMap { $0 }.count, 2)
        XCTAssertEqual(Set(log.items.flatMap { $0 }), [.item(Mac.id("AGREED")), .item(Mac.id("PENDING"))])
        log.clear()
        try c.decide(.keepThisMacs)
        try await c.sync()
        XCTAssertEqual(log.items, [[.item(Mac.id("CONFLICT"))]])
        try await a.coordinator.refresh()
        try await choose(ofA, on: a)
        try await assertSame([a, c], ["SYNTHETIC-AGREED = synthetic-own, hidden", "SYNTHETIC-CONFLICT = synthetic-own, ask",
                                      "SYNTHETIC-PENDING = synthetic-later, ask", "SYNTHETIC-REPLACED = synthetic-newer, ask"])
    }

    /// While this Mac may not write, for a Rotate that it still owes, for another freeze or after an incomplete fetch,
    /// nothing is queued. A newer version that comes meanwhile applies without a conflict.
    func testOwnVersionsWaitUntilThisMacMayWrite() async throws {
        for reason in ["rotate", "freeze", "fetch"] {
            try await startOver()
            let sides = try await sides(), (a, b, c) = (sides.a, sides.b, sides.c), added = try mac("D")
            try await b.rotate()
            try await c.coordinator.refresh()
            let item = try c.create("SYNTHETIC-ONE"), other = try c.create("SYNTHETIC-TWO")
            try await c.sync()
            let ofA = try await meet(sides) { if reason == "rotate" { try await $0.add(added) } else { try await $0.rotate() } }
            if reason == "freeze" { insert(try await a.head(100, at: 9, digest: Mac.digest("other"), epoch: 1)) }
            try await c.coordinator.refresh()
            if reason == "fetch" {
                c.transport.failNext(.fetch, with: .other)
                await assertThrows(SyncTransportError.other) { try await c.coordinator.refresh() }
            }
            try await choose(ofA, on: c, fetches: false)
            try await assertFreeze(reason == "freeze" ? .ahead : nil, on: c, reason)
            let allows = try await c.pass.allowsBuilding
            XCTAssertEqual(allows, reason != "rotate")
            XCTAssertEqual(try intents(c), [], reason)
            let counter = try own(item, on: c).vector.counter(for: c.identity.deviceID)
            insert(try await a.item(item, [(a, 9), (c, counter)], "SYNTHETIC-ONE", "synthetic-newer"))
            if reason == "freeze" { insert(try await a.head()) }
            try await c.coordinator.refresh()
            try await assertFreeze(nil, on: c, reason)
            XCTAssertEqual(try c.vault.syncConflicts(), [], reason)
            XCTAssertEqual(try intents(c), [other], reason)
            XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-newer, ask", "SYNTHETIC-TWO = synthetic-value, ask"], reason)
        }
    }

    /// What an earlier library left on a row stays there, and so does what this Mac wrote under an admission it no longer
    /// has. A Hide that is not published yet goes with the version, whatever that one said.
    func testWhoseVersionsAreWrittenAgain() async throws {
        let sides = try await sides(), (b, c) = (sides.b, sides.c), added = try mac("D")
        try await b.rotate()
        try await c.coordinator.refresh()
        let earlier = try c.create("SYNTHETIC-EARLIER"), before = try c.create("SYNTHETIC-BEFORE")
        let hidden = try c.create("SYNTHETIC-HIDDEN", permission: .allowed)
        try await c.sync()
        func rewrite(_ itemID: SyncID, _ body: (inout SyncItemRecord) throws -> Void) throws {
            try c.vault.store.writeSyncTables { tables in
                var record = try XCTUnwrap(tables.itemRecord(itemID))
                try body(&record)
                try tables.save(record)
            }
        }
        for (itemID, library) in [(earlier, SyncID.random()), (before, Mac.libraryID)] {
            // Above the one that CloudKit has, which would be in a conflict with it.
            let version = try own(itemID, on: c), vector = try version.vector.setting(b.identity.deviceID, to: 99)
            let other = try SyncItemVersion.make(
                kind: .credential, libraryID: library, itemID: itemID, originID: nil, writerAdmission: Mac.digest("earlier"), firstEpoch: 5,
                writtenAt: c.clock.now(), vector: vector, resolves: [], contentFormat: version.contentFormat,
                content: version.content, identity: c.identity)
            try rewrite(itemID) { $0.payload.applied = SyncStoredVersion(SyncInboundItem(version: other, wrapEpoch: 5, systemFields: nil)) }
        }
        try rewrite(hidden) { $0.payload.permission?.choose(.hidden) }
        let row = try payload(earlier, on: c)
        try await leave(sides, for: try await meet(sides) { try await $0.add(added) })
        XCTAssertEqual(try intents(c), [hidden])
        XCTAssertEqual(try c.vault.syncPendingIntents().map(\.permission), [.hidden])
        XCTAssertEqual(try payload(earlier, on: c).applied, row.applied)
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [before], "its writer is no member")
        XCTAssertEqual(try c.vault.syncConflicts(), [])
    }
}
