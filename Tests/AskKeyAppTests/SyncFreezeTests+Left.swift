import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a choice does with the branch that this Mac, C, had followed until then (credential-sync spec → Freeze and branch
/// choice → Choosing): what its Macs wrote is held, as from an ended admission. C's own versions from there are in
/// `SyncFreezeTests+LeftOwn.swift`, Credentials to Change in `SyncFreezeTests+LeftExposures.swift`.
extension SyncFreezeTests {
    /// A knows nothing of what followed after B had added E. C followed B.
    struct Sides {
        let a: Mac, b: Mac, c: Mac, e: Mac
        /// B's Add of E.
        let ofB: SyncStatement
    }

    /// `prepare` happens before the fork, with every Mac online. Those of `others` go offline with A.
    func sides(_ others: String..., prepare: ([Mac]) async throws -> Void = { _ in }) async throws -> Sides {
        var macs = try await library("A", "B", "C")
        for name in others {
            let other = try mac(name)
            try await macs[0].add(other)
            try await other.join(addedBy: macs[0])
            macs.append(other)
        }
        for mac in macs { try await mac.coordinator.refresh() }
        try await prepare(macs)
        for mac in macs { try await mac.sync() }
        for name in ["A"] + others { server.withhold(from: name) }
        let (a, b, c) = (macs[0], macs[1], macs[2]), e = try mac("E"), ofB = try await b.add(e)
        try await e.join(addedBy: b)
        try await c.coordinator.refresh()
        return Sides(a: a, b: b, c: c, e: e, ofB: ofB)
    }

    /// A appends on its own side, where `append` returns the first statement, and C hears of it.
    func meet(_ sides: Sides, _ append: (Mac) async throws -> SyncStatement) async throws -> SyncStatement {
        server.ignoresChangeTags = true
        let ofA = try await append(sides.a)
        server.ignoresChangeTags = false
        server.release(to: "A")
        try await sides.c.coordinator.refresh()
        try await assertFreeze(.fork, on: sides.c)
        return ofA
    }

    /// The choice, and the Rotate that it owes, if any. Everything that waited for them has applied.
    func leave(_ sides: Sides, for ofA: SyncStatement) async throws {
        try await choose(ofA, on: sides.c)
        try await assertFreeze(nil, on: sides.c)
        let tip = try await sides.c.pass.chain.tip
        XCTAssertEqual(try sides.c.vault.syncBinding()?.departuresSettled, tip.digest.rawValue)
    }

    /// Decides every hold on `mac`, as they become ready.
    func decideHolds(_ choice: SyncHoldChoice, on mac: Mac) async throws {
        for _ in 0..<10 {
            guard let hold = try mac.vault.syncHolds().first(where: \.isReady) else { break }
            try mac.vault.decideSyncHolds([hold], choice: hold.choices.contains(choice) ? choice : .discard,
                                          renameSuffix: { _, number in "(copy \(number))" }, using: .accepted)
            try await mac.sync()
        }
        XCTAssertEqual(try mac.vault.syncHolds(), [])
    }

    nonisolated static func group(_ name: String) -> Data { Data(#"{"name":"\#(name)","present":true}"#.utf8) }

    func payload(_ itemID: SyncID, on mac: Mac) throws -> SyncRecordPayload {
        try mac.vault.store.readSyncTables { try XCTUnwrap($0.itemRecord(itemID)?.payload) }
    }

    // MARK: Withdrawn

    /// E, which the chosen side does not have, or B, which A removed there, wrote a credential, the version under one of
    /// C's own, one side of a conflict, a branch, a group and a credential whose name is taken. None is in force after the
    /// choice, and after a Keep and after a Discard both Macs of the chosen side show the same.
    func testWhatTheBranchLeftBroughtIsHeld() async throws {
        for (isRemoved, choice) in [(false, SyncHoldChoice.keep), (false, .discard), (true, .keep), (true, .discard)] {
            try await startOver()
            let what = "B removed: \(isRemoved), \(choice)"
            let sides = try await sides(prepare: { macs in
                for (index, name) in ["OVER", "SIDE", "ORIGIN", "TAKEN"].enumerated() {
                    self.insert(try await macs[0].item(Mac.id(name), [(macs[0], UInt64(index + 5))], "SYNTHETIC-\(name)"))
                }
                for mac in macs { try await mac.coordinator.refresh() }
            })
            let (a, c) = (sides.a, sides.c), writer = isRemoved ? sides.b : sides.e, epoch: UInt32 = isRemoved ? 2 : 1
            if isRemoved { try await writer.rotate() }
            try await c.coordinator.refresh()
            insert(try await writer.item(Mac.id("NEW"), [(writer, 1)], "SYNTHETIC-NEW", permission: .allowed, epoch: epoch))
            insert(try await writer.item(Mac.id("OVER"), [(a, 5), (writer, 2)], "SYNTHETIC-OVER", "synthetic-left", epoch: epoch))
            try await c.sync()
            try c.change("SYNTHETIC-OVER", to: "synthetic-own")
            try await c.sync()
            XCTAssertNotNil(try payload(Mac.id("OVER"), on: c).fallback)
            try c.change("SYNTHETIC-SIDE", to: "synthetic-own")
            insert(try await writer.item(Mac.id("SIDE"), [(a, 6), (writer, 3)], "SYNTHETIC-SIDE", "synthetic-left", epoch: epoch))
            insert(try await writer.sealed(try writer.version(
                Mac.id("branch"), [(a, 2), (writer, 4)], kind: .branch, origin: Mac.id("ORIGIN"),
                content: Mac.content("SYNTHETIC-ORIGIN", "synthetic-left", permission: .hidden), epoch: epoch), epoch: epoch))
            insert(try await writer.sealed(try writer.version(Mac.id("group"), [(writer, 5)], kind: .group,
                                                              content: Self.group("SYNTHETIC-GROUP"), epoch: epoch), epoch: epoch))
            insert(try await writer.item(Mac.id("clash"), [(writer, 6)], "SYNTHETIC-TAKEN", "synthetic-left", epoch: epoch))
            try await c.sync()
            XCTAssertEqual(try c.credentials, [
                "SYNTHETIC-NEW = synthetic-value, allowed", "SYNTHETIC-ORIGIN = synthetic-value, hidden",
                "SYNTHETIC-OVER = synthetic-own, ask", "SYNTHETIC-SIDE = synthetic-own, ask", "SYNTHETIC-TAKEN = synthetic-value, ask"
            ], what)
            XCTAssertEqual(try c.vault.listCredentialGroups(), ["SYNTHETIC-GROUP"])
            XCTAssertEqual(Set(try c.vault.syncConflicts().map(\.itemID)), [Mac.id("SIDE"), Mac.id("ORIGIN")])
            XCTAssertEqual(try c.vault.syncCollisions().map(\.itemID), [Mac.id("clash")])

            let removed = try sides.b.admission, added = try mac("D")
            let ofA = try await meet(sides) { if isRemoved { try await $0.remove(removed) } else { try await $0.add(added) } }
            try await leave(sides, for: ofA)
            let holds = try c.vault.syncHolds()
            XCTAssertEqual(Set(holds.map(\.itemID)), [Mac.id("NEW"), Mac.id("SIDE"), Mac.id("branch"), Mac.id("clash")], what)
            XCTAssertEqual(holds.filter(\.isWithdrawn).map(\.itemID), [Mac.id("NEW")], what)
            XCTAssertEqual(holds.map(\.macName), holds.map { _ in writer.name }, "\(what): also of a Mac that only the branch left had")
            XCTAssertEqual(holds.map(\.wasRemoved), holds.map { _ in isRemoved }, what)
            XCTAssertEqual(try c.credentials, [
                "SYNTHETIC-NEW = synthetic-value, hidden", "SYNTHETIC-ORIGIN = synthetic-value, ask",
                "SYNTHETIC-OVER = synthetic-own, ask", "SYNTHETIC-SIDE = synthetic-own, ask", "SYNTHETIC-TAKEN = synthetic-value, ask"
            ], what)
            XCTAssertNil(try payload(Mac.id("OVER"), on: c).fallback, what)
            XCTAssertEqual(try c.vault.listCredentialGroups(), [], what)
            XCTAssertEqual(try c.vault.syncConflicts(), [], what)
            XCTAssertEqual(try c.vault.syncCollisions(), [], what)

            // The name that the held one takes is C's to give up first.
            if choice == .keep { try c.edit(Mac.id("TAKEN"), "SYNTHETIC-RENAMED", "synthetic-value") }
            try await decideHolds(choice, on: c)
            // C never had a record of the collision, so its first save is refused. The one that comes back with that is
            // under an epoch of the branch left, and only the person can let C save over it.
            XCTAssertEqual(try c.setAside, isRemoved ? [SyncRecordName.item(Mac.id("clash")).text] : [], what)
            if isRemoved {
                try c.vault.ignoreSyncSetAsideRecords(using: .accepted)
                try await c.sync()
            }
            try await a.coordinator.refresh()
            try await choose(ofA, on: a)
            try await assertSame([a, c], nil, what)
            let shown = try a.shown, isKept = choice == .keep
            XCTAssertEqual(shown.contains("SYNTHETIC-NEW = synthetic-value, allowed"), isKept, what)
            for name in ["SIDE", "ORIGIN"] {
                XCTAssertEqual(shown.contains { $0.hasPrefix("SYNTHETIC-\(name) = synthetic-left") }, isKept, "\(name), " + what)
            }
            XCTAssertEqual(shown.contains("SYNTHETIC-TAKEN = synthetic-left, ask"), isKept, what)
            XCTAssertTrue(shown.contains("SYNTHETIC-OVER = synthetic-own, ask"), what)
            XCTAssertFalse(shown.contains { $0.hasPrefix("group") }, what)
        }
    }

    /// A Mac that is a member on both sides wrote on the one left, under an epoch that the other does not have yet. Its
    /// version stays in force, and C does not publish it: B writes that again itself.
    func testWhatAMemberOfBothSidesWroteStays() async throws {
        let sides = try await sides(), (b, c) = (sides.b, sides.c), added = try mac("D")
        for _ in 0..<3 { try await b.rotate() }
        try await c.coordinator.refresh()
        insert(try await b.item(Mac.id("item"), [(b, 1)], "SYNTHETIC-ONE", permission: .allowed, epoch: 4))
        try await c.coordinator.refresh()
        try await leave(sides, for: try await meet(sides) { try await $0.add(added) })
        XCTAssertEqual(try c.vault.syncHolds(), [])
        XCTAssertEqual(try c.vault.syncPendingIntents(), [])
        XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-value, allowed"])
    }

    /// Both sides have the epoch of a held version, so its record still opens. Read again from the start, it is held and
    /// not set aside, which would stop the send that a Keep needs.
    func testAHeldVersionFetchedAgainStaysHeld() async throws {
        let sides = try await sides(), (a, c, e) = (sides.a, sides.c, sides.e), added = try mac("D")
        insert(try await e.item(Mac.id("item"), [(e, 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await c.coordinator.refresh()
        let ofA = try await meet(sides) { try await $0.add(added) }
        try await leave(sides, for: ofA)
        try c.write(#"DELETE FROM "sync_state" WHERE "key" = 'transport'"#)
        try await c.relaunch()
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.setAside, [])
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [Mac.id("item")])
        try await decideHolds(.keep, on: c)
        try await a.coordinator.refresh()
        try await choose(ofA, on: a)
        try await assertSame([a, c], ["SYNTHETIC-ONE = synthetic-value, allowed"])
    }

    /// A copy of a held version whose signatures do not verify, from a writer that this chain does not know, refreshes how the
    /// held one is wrapped, and never takes its place.
    func testACopyWithOtherSignaturesDoesNotReplaceAHeldVersion() async throws {
        let sides = try await sides(), (c, e) = (sides.c, sides.e), added = try mac("D")
        let version = try e.version(Mac.id("item"), [(e, 1)], content: Mac.content("SYNTHETIC-ONE"))
        insert(try await e.sealed(version))
        try await c.coordinator.refresh()
        try await leave(sides, for: try await meet(sides) { try await $0.add(added) })
        func held() throws -> SyncStoredVersion? { try c.vault.store.readSyncTables { try $0.heldRows() }.first?.arrival.version }
        let before = try XCTUnwrap(held())
        XCTAssertEqual(before.bytes, version.bytes)
        var bytes = version.bytes
        bytes[bytes.count - HybridSignature.byteCount] ^= 1
        let copy = try SyncItemVersion(bytes: bytes)
        XCTAssertEqual(copy.digest, version.digest)
        insert(try await e.sealed(copy))
        try await c.coordinator.refresh()
        let after = try XCTUnwrap(held())
        XCTAssertNotEqual(after.systemFields, before.systemFields)
        XCTAssertEqual(after.bytes, version.bytes)
    }

    /// Two Adds end nobody's admission. A held row that stops opening is made anew all the same.
    func testAHeldRowThatStopsOpeningAfterAChoice() async throws {
        let sides = try await sides(), (c, e) = (sides.c, sides.e), added = try mac("D")
        insert(try await e.item(Mac.id("item"), [(e, 1)], "SYNTHETIC-ONE", permission: .allowed))
        try await c.coordinator.refresh()
        try await leave(sides, for: try await meet(sides) { try await $0.add(added) })
        let holds = try c.vault.syncHolds()
        XCTAssertEqual(holds.map(\.itemID), [Mac.id("item")])
        try c.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)
        XCTAssertEqual(try c.vault.syncHolds(), SyncDecisionList(missingCount: 1))
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.vault.syncHolds().map(\.digest), holds.map(\.digest))
        XCTAssertEqual(try c.credentials, ["SYNTHETIC-ONE = synthetic-value, hidden"])
    }

    /// A collision that could not be made a hold is one after the next pass, though that one withdraws nothing any more.
    func testACollisionThatFailsToBecomeAHoldIsOfferedAgain() async throws {
        let sides = try await sides(prepare: { macs in
            self.insert(try await macs[0].item(Mac.id("taken"), [(macs[0], 1)], "SYNTHETIC-ONE"))
        }), (c, e) = (sides.c, sides.e), added = try mac("D")
        insert(try await e.item(Mac.id("clash"), [(e, 1)], "SYNTHETIC-ONE", "synthetic-left"))
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.vault.syncCollisions().count, 1)
        let ofA = try await meet(sides) { try await $0.add(added) }
        try c.write("""
            CREATE TRIGGER "synthetic" BEFORE DELETE ON "sync_held" BEGIN SELECT RAISE(ABORT, 'synthetic'); END
            """)
        try await leave(sides, for: ofA)
        XCTAssertEqual(try c.vault.syncCollisions().count, 1)
        try c.write(#"DROP TRIGGER "synthetic""#)
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.vault.syncCollisions(), [])
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [Mac.id("clash")])
    }

    // MARK: Nothing left

    /// A chose the side it had followed, and N, offline from before the fork, had followed neither. Both keep what they
    /// had: the version that an earlier Remove held, what that listed, and A's own version under its own side's epoch.
    func testAMacThatLeavesNoBranchChangesNothing() async throws {
        let sides = try await sides("N", prepare: { macs in
            let g = try self.mac("G"), a = macs[0]
            try await a.add(g)
            try await g.join(addedBy: a)
            self.insert(try await g.item(Mac.id("before"), [(g, 1)], "SYNTHETIC-BEFORE", permission: .allowed))
            for mac in macs { try await mac.coordinator.refresh() }
            try await a.remove(g.admission)
        }), (a, b, c, e) = (sides.a, sides.b, sides.c, sides.e), n = try XCTUnwrap(macs.first { $0.name == "N" })
        insert(try await e.item(Mac.id("item"), [(e, 1)], "SYNTHETIC-LEFT", permission: .allowed, epoch: 2))
        try await c.coordinator.refresh()
        try await b.rotate()
        func kept(_ mac: Mac) throws -> [String] {
            try mac.credentials + mac.vault.syncHolds().map { "hold \($0.itemID) \($0.isWithdrawn)" }
                + mac.vault.syncCredentialsToChange().map { "\($0)" } + mac.vault.syncPendingIntents().map { "\($0)" }
                + mac.vault.syncBuiltVersions().map { "\($0)" }
        }
        var before = [String: [String]]()
        let ofA = try await meet(sides) { a in
            let ofA = try await a.rotate()
            try a.create("SYNTHETIC-OWN", permission: .allowed)
            try await a.sync()
            for mac in [a, n] { before[mac.name] = try kept(mac) }
            return ofA
        }
        XCTAssertEqual(before["A"]?.contains("SYNTHETIC-OWN = synthetic-value, allowed"), true)
        XCTAssertEqual(before["N"]?.contains("SYNTHETIC-BEFORE = synthetic-value, hidden"), true)
        server.release(to: "N")
        for mac in [a, n] {
            try await mac.coordinator.refresh()
            try await assertFreeze(.fork, on: mac)
            // Nothing waits for a complete fetch, as what a Mac wrote on a branch it left does.
            mac.transport.failNext(.fetch, with: .other)
            await assertThrows(SyncTransportError.other) { try await mac.coordinator.refresh() }
            try await choose(ofA, on: mac, fetches: false)
            let tip = try await mac.pass.chain.tip
            XCTAssertEqual(try mac.vault.syncBinding()?.departuresSettled, tip.digest.rawValue, mac.name)
            try await mac.coordinator.refresh()
            try await assertFreeze(nil, on: mac)
            // N has read A's own credential by now.
            let own = mac.name == "A" ? [] : ["SYNTHETIC-OWN = synthetic-value, allowed"]
            XCTAssertEqual(try kept(mac).filter { !own.contains($0) }, before[mac.name], mac.name)
        }
        // C, which does leave one, still holds what the Remove held before the fork.
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [Mac.id("before")])
        try await leave(sides, for: ofA)
        XCTAssertEqual(Set(try c.vault.syncHolds().map(\.itemID)), [Mac.id("before"), Mac.id("item")])
    }

    /// The side that C chooses forks once more, over B's Remove. What it left is withdrawn at the first choice, and stays so;
    /// its own version is written again after the second, once the Mac is not frozen any more. B could read that one too.
    func testTwoForksChosenOneAfterTheOther() async throws {
        let sides = try await sides(), (b, c, e) = (sides.b, sides.c, sides.e), d = try mac("D")
        insert(try await e.item(Mac.id("item"), [(e, 1)], "SYNTHETIC-LEFT", permission: .allowed))
        try await b.rotate()
        try await c.coordinator.refresh()
        try c.create("SYNTHETIC-OWN")
        try await c.sync()
        var second: SyncStatement?
        let ofA = try await meet(sides) { a in
            let ofA = try await a.add(d)
            self.server.withhold(from: "D") { $0 == sides.ofB.recordName.text }
            try await d.join(addedBy: a)
            try await a.coordinator.refresh()
            second = try await self.fork(a, { try await a.remove(b.admission) }, { try await d.rotate() }).0
            return ofA
        }
        try await choose(ofA, on: c)
        try await assertFreeze(.fork, on: c)
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [Mac.id("item")])
        XCTAssertEqual(try c.vault.syncPendingIntents(), [])
        let binding = try XCTUnwrap(c.vault.syncBinding())
        XCTAssertNotEqual(binding.departuresSettled, binding.following)
        try await leave(sides, for: try XCTUnwrap(second))
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [Mac.id("item")])
        XCTAssertEqual(try c.vault.syncPendingIntents().count, 1)
        let exposed = try c.vault.syncCredentialsToChange()
        XCTAssertEqual(exposed.map(\.admission), [try b.admission])
        XCTAssertEqual(exposed.first?.lastEpoch, 1)
        XCTAssertEqual(exposed.first?.entries.map(\.name).sorted(), ["SYNTHETIC-LEFT", "SYNTHETIC-OWN"])
        try await c.sync()
        XCTAssertTrue(try c.isIdle)
        let own = try await onServer(try c.item("SYNTHETIC-OWN"), for: c), tip = try await c.pass.chain.tip
        XCTAssertEqual(tip, second)
        XCTAssertEqual(own?.firstEpoch, 2)
    }

    // MARK: Stops

    /// Stopped after any commit between the choice and the mark, a new coordinator ends in the same state. The mark comes in
    /// one commit with the version that is written again, so that is never lost and never queued twice.
    func testAStopWhileABranchIsLeft() async throws {
        var ofA: SyncStatement!, settled: Data?
        func finish(_ c: Mac) async throws {
            try await c.coordinator.refresh()
            if try await !c.coordinator.openForks.isEmpty { try await self.choose(ofA, on: c) }
            let tip = try await c.pass.chain.tip
            XCTAssertEqual(try c.vault.syncBinding()?.departuresSettled, tip.digest.rawValue)
            XCTAssertEqual(try c.vault.syncPendingIntents().count, 1)
        }
        try await stopEverywhere({
            let sides = try await self.sides(), (b, c, e) = (sides.b, sides.c, sides.e), added = try self.mac("D")
            self.insert(try await e.item(Mac.id("item"), [(e, 1)], "SYNTHETIC-LEFT", permission: .allowed))
            try await b.rotate()
            try await c.coordinator.refresh()
            try c.create("SYNTHETIC-OWN")
            try await c.sync()
            ofA = try await self.meet(sides) { try await $0.add(added) }
            settled = try c.vault.syncBinding()?.departuresSettled
            return c
        }, { try await self.choose(ofA, on: $0) }, again: finish, atLeast: 12) { c, message in
            let isSettled = try c.vault.syncBinding()?.departuresSettled != settled
            XCTAssertEqual(try c.vault.syncPendingIntents().count, isSettled ? 1 : 0, message)
            let isLeft = try c.vault.syncBinding()?.freeze == nil
            XCTAssertEqual(try c.credentials.contains("SYNTHETIC-LEFT = synthetic-value, allowed"), false, message)
            XCTAssertTrue(try !isLeft || c.vault.syncHolds().map(\.itemID) == [Mac.id("item")], message)
        }
    }
}
