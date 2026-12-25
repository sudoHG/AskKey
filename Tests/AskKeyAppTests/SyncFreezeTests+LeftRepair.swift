import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Repair after a choice at a fork (credential-sync spec → Sending → Repair; Freeze and branch choice → Choosing).
extension SyncFreezeTests {
    /// E, which the chosen side does not have, wrote a new credential and a version over one of A's. CloudKit loses the
    /// first, and loses or rolls back the second. C holds both and repairs neither, for hours. Once the person has discarded
    /// them, A's version is saved again, and both Macs of the chosen side show the same.
    func testWhatTheBranchLeftBroughtIsNotRepaired() async throws {
        for isRolledBack in [false, true] {
            try await startOver()
            let what = "rolled back: \(isRolledBack)", over = Mac.id("OVER"), new = Mac.id("NEW")
            let sides = try await sides(prepare: { macs in
                self.insert(try await macs[0].item(over, [(macs[0], 5)], "SYNTHETIC-OVER"))
                for mac in macs { try await mac.coordinator.refresh() }
            })
            let (a, c, e) = (sides.a, sides.c, sides.e), older = try record(.item(over))
            insert(try await e.item(new, [(e, 1)], "SYNTHETIC-NEW"))
            insert(try await e.item(over, [(a, 5), (e, 2)], "SYNTHETIC-OVER", "synthetic-left"))
            try await c.sync()
            XCTAssertEqual(try c.credentials, ["SYNTHETIC-NEW = synthetic-value, ask", "SYNTHETIC-OVER = synthetic-left, ask"], what)
            let added = try mac("D"), ofA = try await meet(sides) { try await $0.add(added) }
            try await leave(sides, for: ofA)
            XCTAssertEqual(Set(try c.vault.syncHolds().map(\.itemID)), [new, over], what)

            let log = try await c.logged()
            for id in [new, over] { server.deleteRecord(named: SyncRecordName.item(id).text, in: Mac.libraryID) }
            if isRolledBack { insert(older) }
            for _ in 0..<3 {
                try await c.sync()
                c.clock.advance(by: 3_600)
            }
            XCTAssertEqual(log.items, [], what)
            let status = try await c.status
            XCTAssertEqual(status.repairCount, 0, what)

            try await decideHolds(.discard, on: c)
            try await a.coordinator.refresh()
            try await choose(ofA, on: a)
            try await assertSame([a, c], ["SYNTHETIC-OVER = synthetic-value, ask"], what)
            let there = server.records(in: Mac.libraryID).map(\.name).filter { $0.hasPrefix("i") }
            XCTAssertTrue(there.contains(older.name), what)
        }
    }

    /// A removed B and saved every record again under its new epoch, while B, which knew nothing of that, added D. C had
    /// followed A and chooses B's side, whose Rotate brings an epoch with the same number and another key. D opens none of the
    /// records then, and B sets them aside. C saves each of them once more, also after B's Rotate and a head of B's that lists
    /// them all. From then on every Mac of the chosen side reads the library, A too once it has chosen, and nobody saves
    /// anything again.
    func testTheRecordsOfTheBranchLeftAreSavedAgain() async throws {
        let names = ["SYNTHETIC-ONE", "SYNTHETIC-THREE", "SYNTHETIC-TWO"], shown = names.map { "\($0) = synthetic-value, ask" }
        for isOtherFirst in [false, true] {
            try await startOver()
            let what = "B chose first: \(isOtherFirst)", macs = try await library("A", "B", "C"), d = try mac("D")
            let (a, b, c) = (macs[0], macs[1], macs[2]), ids = try zip(macs, names).map { try $0.create($1) }
            let vault = a.vault, target = try b.admission
            try await assertSame(macs, shown, what)
            func epochs() throws -> [Int64] { try ids.map { try record(.item($0)).epoch } }
            func minuteLater(_ macs: [Mac]) async throws {
                for mac in macs {
                    mac.clock.advance(by: 60)
                    try await mac.sync()
                }
            }

            server.withhold(from: "B")
            try await a.coordinator.append { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault) }
            try await minuteLater([a, c])
            XCTAssertEqual(try epochs(), [2, 2, 2], what)
            server.ignoresChangeTags = true
            let ofB = try await b.add(d)
            server.ignoresChangeTags = false
            server.release(to: "B")
            let logs = [try await b.logged(), try await c.logged()]
            for mac in [b, c] { try await assertFreeze(.fork, on: mac, what) }
            for mac in isOtherFirst ? [b, c] : [c, b] {
                try await choose(ofB, on: mac)
                try await assertFreeze(nil, on: mac, what)
                try await minuteLater([mac])
                if mac === b, isOtherFirst {
                    let head = try XCTUnwrap(b.keptHead(b.admission))
                    XCTAssertEqual(Set(head.versions.map(\.itemID)), Set(ids), what)
                    XCTAssertEqual(try Set(b.setAside.filter { $0.hasPrefix("i") }), Set(ids.map { SyncRecordName.item($0).text }), what)
                }
            }
            XCTAssertEqual(logs[0].items, [], what)
            XCTAssertEqual(logs[1].items.flatMap { $0 }.map(\.text).sorted(), ids.map { SyncRecordName.item($0).text }.sorted(), what)
            XCTAssertEqual(try epochs(), [2, 2, 2], what)
            let status = try await c.status
            XCTAssertEqual(status.olderEpochCount, 0, what)

            try await d.join(addedBy: b)
            let log = try await a.logged()
            try await choose(ofB, on: a)
            let all = [a, b, c, d]
            for _ in 0..<2 { try await minuteLater(all) }
            try await assertSame(all, shown, what)
            for mac in all { XCTAssertEqual(try mac.setAside, [], "\(mac.name), \(what)") }
            for id in ids {
                let there = try await onServer(id, for: d)
                XCTAssertNotNil(there, what)
            }
            for mac in all { mac.clock.advance(by: 3_600) }
            try await minuteLater(all)
            XCTAssertEqual(log.items, [], what)
            XCTAssertEqual(logs[0].items, [], what)
            XCTAssertEqual(logs[1].items.flatMap { $0 }.count, 3, what)
        }
    }
}
