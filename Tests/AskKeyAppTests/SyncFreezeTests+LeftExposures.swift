import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Credentials to Change after a choice that left the branch this Mac, C, had followed (credential-sync spec → Removal,
/// leaving, erase and reset → Credentials to Change).
extension SyncFreezeTests {
    private func departure(_ admission: SyncDigest, on mac: Mac) throws -> SyncDepartureExposure? {
        try mac.vault.syncCredentialsToChange().first { $0.admission == admission }
    }

    private func names(_ departure: SyncDepartureExposure?) -> [String] { departure?.entries.map(\.name).sorted() ?? [] }

    /// How many values are kept for the credential in the row of `admission`.
    private func valueCount(_ name: String, in admission: SyncDigest, on mac: Mac) throws -> Int? {
        try mac.vault.store.readSyncTables { try $0.exposure(admission) }?.entries.first { $0.name == name }?.values.count
    }

    /// A Remove at epoch 1 with another answer than `SyncTestMac.remove` signs.
    private func removeLost(_ target: SyncDigest, by mac: Mac) async throws -> SyncStatement {
        try await mac.coordinator.append { pass in
            SyncChainDraft(body: .remove(target: target, exposure: .lostOrOutOfControl, newEpoch: 2, departed: [], recoveryKey: .keep),
                           epochKeys: pass.keyring.epochKeys.merging([2: .init(size: .bits256)]) { $1 })
        }
    }

    /// The chosen side alone removed B. On the other one B could read all that C wrote there, whatever its epoch: what
    /// CloudKit has, and what it may have. What never left C, and what comes later, B could not.
    func testARemoveOfTheChosenSideListsWhatTheOtherSideShowed() async throws {
        let sides = try await sides(prepare: { macs in
            self.insert(try await macs[0].item(Mac.id("before"), [(macs[0], 1)], "SYNTHETIC-BEFORE"))
        }), (a, c) = (sides.a, sides.c), target = try sides.b.admission
        try await sides.b.rotate()
        try await c.coordinator.refresh()
        try c.create("SYNTHETIC-LEFT")
        try await c.sync()
        try c.create("SYNTHETIC-HANDED")
        for value in ["synthetic-second", nil] {
            c.transport.failNext(.send, with: .timedOut)
            try await c.send()
            c.clock.advance(by: 60)
            if let value { try c.change("SYNTHETIC-HANDED", to: value) }
        }
        XCTAssertEqual(try c.vault.syncBuiltVersions().map(\.handedOver), [true])
        try c.create("SYNTHETIC-LOCAL")
        let ofA = try await meet(sides) { try await $0.remove(target) }
        // Over an incomplete fetch the branch left is not settled yet.
        c.transport.failNext(.fetch, with: .other)
        await assertThrows(SyncTransportError.other) { try await c.coordinator.refresh() }
        try await choose(ofA, on: c, fetches: false)
        XCTAssertEqual(names(try departure(target, on: c)), ["SYNTHETIC-BEFORE", "SYNTHETIC-HANDED", "SYNTHETIC-LEFT"])
        XCTAssertEqual(try departure(target, on: c)?.lastEpoch, 1)
        XCTAssertEqual(try valueCount("SYNTHETIC-HANDED", in: target, on: c), 2, "the one it replaced too")
        insert(try await a.item(Mac.id("after"), [(a, 2)], "SYNTHETIC-AFTER", epoch: 2))
        for _ in 0..<2 {
            c.transport.failNext(.fetch, with: .other, after: 1)
            await assertThrows(SyncTransportError.other) { try await c.coordinator.refresh() }
            XCTAssertTrue(try c.credentials.contains("SYNTHETIC-AFTER = synthetic-value, ask"))
            XCTAssertEqual(names(try departure(target, on: c)), ["SYNTHETIC-BEFORE", "SYNTHETIC-HANDED", "SYNTHETIC-LEFT"])
        }
        try await c.coordinator.refresh()
        XCTAssertEqual(names(try departure(target, on: c)), ["SYNTHETIC-BEFORE", "SYNTHETIC-HANDED", "SYNTHETIC-LEFT"])
    }

    /// N departed on both sides, by another statement on each. The row takes the statement, the epoch and the signed answer
    /// of the chosen one, also when that is a Leave, which has none, and keeps its entries and the answer given here.
    func testADepartureOnBothSidesTakesTheChosenOnes() async throws {
        for leaves in [false, true] {
            try await startOver()
            let sides = try await sides("N", prepare: { macs in
                self.insert(try await macs[0].item(Mac.id("before"), [(macs[0], 1)], "SYNTHETIC-BEFORE"))
            }), (b, c) = (sides.b, sides.c), n = try XCTUnwrap(macs.first { $0.name == "N" }), target = try n.admission
            try await b.rotate()
            try await c.coordinator.refresh()
            try c.create("SYNTHETIC-LEFT")
            try await c.sync()
            let removal = try await b.remove(target)
            try await c.coordinator.refresh()
            var row = try XCTUnwrap(departure(target, on: c))
            XCTAssertEqual(row.statement, removal.digest)
            XCTAssertEqual(row.lastEpoch, 2)
            XCTAssertEqual(row.answer, .replacedOrReset)
            XCTAssertEqual(names(row), ["SYNTHETIC-BEFORE", "SYNTHETIC-LEFT"])
            let ofA = try await meet(sides) { a in
                if leaves { return try await n.leave() }
                return try await self.removeLost(target, by: a)
            }
            if leaves {
                try await choose(ofA, on: c, fetches: false)
            } else {
                try await leave(sides, for: ofA)
            }
            row = try XCTUnwrap(departure(target, on: c))
            XCTAssertEqual(row.statement, ofA.digest)
            XCTAssertEqual(row.lastEpoch, 1)
            XCTAssertEqual(row.answer, leaves ? nil : .lostOrOutOfControl)
            XCTAssertEqual(names(row), ["SYNTHETIC-BEFORE", "SYNTHETIC-LEFT"])
        }
    }

    /// N left on the branch left, where the person said here what became of it. The chosen one says it in a signed answer,
    /// which counts, and the one given here stays beside it.
    func testAnAnswerGivenHereStaysUnderASignedOne() async throws {
        let sides = try await sides("N"), c = sides.c, n = try XCTUnwrap(macs.first { $0.name == "N" }), target = try n.admission
        server.release(to: "N")
        try await n.coordinator.refresh()
        let left = try await n.leave()
        try await c.coordinator.refresh()
        try c.vault.answerSyncDeparture(admission: target, exposure: .replacedOrReset)
        var row = try XCTUnwrap(departure(target, on: c))
        XCTAssertEqual(row.statement, left.digest)
        XCTAssertEqual(row.answer, .replacedOrReset)
        let ofA = try await meet(sides) { try await self.removeLost(target, by: $0) }
        try await leave(sides, for: ofA)
        row = try XCTUnwrap(departure(target, on: c))
        XCTAssertEqual(row.statement, ofA.digest)
        XCTAssertEqual(row.answer, .lostOrOutOfControl)
        let stored = try c.vault.store.readSyncTables { try $0.exposure(target) }
        XCTAssertEqual(stored?.localAnswer, SyncStatement.Exposure.replacedOrReset.rawValue)
    }

    /// The branch left alone removed N, which is a member on the chosen one: its row goes. The rows of a Mac that only the
    /// branch left had and of an earlier library's stay, though this chain knows neither.
    func testADepartureOfTheBranchLeftAlone() async throws {
        let sides = try await sides("N", prepare: { macs in
            self.insert(try await macs[0].item(Mac.id("before"), [(macs[0], 1)], "SYNTHETIC-BEFORE"))
        }), (b, c) = (sides.b, sides.c), member = try XCTUnwrap(macs.first { $0.name == "N" }).admission
        let known = try sides.e.admission, earlier = Mac.digest("earlier"), added = try mac("D")
        for target in [member, known] { try await b.remove(target) }
        try await c.coordinator.refresh()
        try c.vault.recordSyncExposures([SyncExposure(admission: earlier, lastEpoch: 1, answer: nil, statement: Mac.digest("statement"))])
        let rows = try [known, earlier].map { try XCTUnwrap(departure($0, on: c)) }
        XCTAssertEqual(names(try departure(member, on: c)), ["SYNTHETIC-BEFORE"])
        try await leave(sides, for: try await meet(sides) { try await $0.add(added) })
        XCTAssertNil(try departure(member, on: c))
        XCTAssertEqual(try [known, earlier].map { try departure($0, on: c) }, rows)
        XCTAssertEqual(try c.vault.syncCredentialsToChange().count, 2)
    }

    /// The chosen side added F and removed it again. F never was on the branch left, so what was written there counts by
    /// its epoch, as for any other departure.
    func testAMacThatOnlyTheChosenSideHadIsListedByEpoch() async throws {
        let sides = try await sides(prepare: { macs in
            self.insert(try await macs[0].item(Mac.id("before"), [(macs[0], 1)], "SYNTHETIC-BEFORE"))
        }), (b, c) = (sides.b, sides.c), f = try mac("F")
        try await b.rotate()
        try await c.coordinator.refresh()
        try c.create("SYNTHETIC-LEFT")
        try await c.sync()
        let ofA = try await meet(sides) { a in
            let ofA = try await a.add(f)
            try await a.remove(ofA.digest)
            return ofA
        }
        try await leave(sides, for: ofA)
        XCTAssertEqual(names(try departure(ofA.digest, on: c)), ["SYNTHETIC-BEFORE"])
        XCTAssertEqual(try c.vault.syncCredentialsToChange().count, 1)
    }
}
