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
}
