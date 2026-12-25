import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a repair never overwrites, and what it leaves to another member.
extension SyncRepairTests {
    /// Every one of these syncs over three hours, and none of them sends the item's record.
    private func assertNoRepair(_ subject: Subject, by macs: [Mac], _ message: String, file: StaticString = #filePath,
                                line: UInt = #line) async throws {
        let before = subject.sends
        for _ in 0..<4 {
            for mac in macs { try await mac.sync(file: file, line: line) }
            advance(macs, by: 3_600)
        }
        XCTAssertEqual(subject.sends, before, message, file: file, line: line)
    }

    // MARK: What this Mac has not taken in

    /// A removed Mac's version waits for the person. Whatever becomes of its record meanwhile, nothing goes over it before
    /// that, and afterwards all have the same.
    func testNothingGoesOverAHeldVersion() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B", "C"), a = subject.macs[0], b = subject.macs[1], c = subject.macs[2]
            let there = try await onServer(subject.id, for: a), counter = try XCTUnwrap(there).vector.counter(for: a.identity.deviceID)
            let edit = try await c.item(subject.id, [(a, counter), (c, 1)], Self.one, "synthetic-c", epoch: 2)
            try await a.remove(c.admission)
            try await assertSame([a, b])
            insert(edit)
            for mac in [a, b] { try await mac.coordinator.refresh() }
            XCTAssertEqual(try [a, b].map { try $0.vault.syncHolds().count }, [1, 1])
            damage(subject, how)
            try await assertNoRepair(subject, by: [a, b], "\(how)")
            let status = try await a.status
            XCTAssertEqual(status.repairCount, 0, "\(how)")

            for mac in [a, b] {
                try mac.vault.decideSyncHolds([try XCTUnwrap(mac.vault.syncHolds().first)], choice: .discard,
                                              renameSuffix: { _, number in "(\(number))" }, using: .accepted)
            }
            try await assertSame([a, b], Self.shown, "\(how)")
        }
    }

    /// A record that does not open is somebody's, until the person ignores it. Then it is replaced, as one that is missing,
    /// and only that very record.
    func testARecordSetAsideIsRepairedOnceItIsIgnored() async throws {
        let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
        func refused(_ byte: UInt8) throws -> SyncFetchedRecord {
            var record = subject.olderWrap
            record.body = Data(repeating: byte, count: 64)
            return record
        }
        insert(try refused(1))
        try await assertNoRepair(subject, by: macs, "set aside")
        XCTAssertEqual(try a.setAside, [subject.name.text])
        var status = try await a.status
        XCTAssertEqual(status.repairCount, 0)

        try a.vault.ignoreSyncSetAsideRecords(using: .accepted)
        status = try await a.status
        XCTAssertEqual(status.repairCount, 1)
        // Another one comes after the fetch that a choice asks for, and nobody has ignored that.
        try await a.coordinator.refresh()
        insert(try refused(2))
        try await a.send()
        XCTAssertEqual(subject.sends, [1, 0])
        XCTAssertEqual(try record(subject.name).body, try refused(2).body)
        try await assertNoRepair(subject, by: macs, "set aside again")

        try a.vault.ignoreSyncSetAsideRecords(using: .accepted)
        try await a.sync()
        XCTAssertEqual(subject.sends, [2, 0])
        try await assertWhole(subject)
        XCTAssertEqual(try a.setAside, [])
        try await b.sync()
        XCTAssertEqual(try b.setAside, [])
        try await assertSame(macs, Self.shown)
        XCTAssertEqual(subject.sends, [2, 0])
    }

    /// The three damages to a record that was set aside, ignored or not. What was set aside is gone with them, so nothing
    /// waits for the person any more.
    func testADamageAfterARecordWasSetAsideIsRepairedOnce() async throws {
        for how in Damage.allCases {
            for ignores in [false, true] {
                try await startOver()
                let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], what = "\(how), ignored: \(ignores)"
                var refused = subject.olderWrap
                refused.body = Data(count: 64)
                insert(refused)
                for mac in macs {
                    try await mac.coordinator.refresh()
                    if ignores { try mac.vault.ignoreSyncSetAsideRecords(using: .accepted) }
                    XCTAssertEqual(try mac.setAside, [subject.name.text], what)
                }
                damage(subject, how)
                for _ in 0..<3 {
                    for mac in macs { try await mac.sync() }
                    advance(macs, by: 3_600)
                }
                XCTAssertEqual(subject.sends, [1, 0], what)
                try await assertWhole(subject, what)
                XCTAssertEqual(try a.setAside, [], what)
                try await assertSame(macs, Self.shown, what)
            }
        }
    }

    /// The marker of a record says nothing any more once it does not open, so nobody has ignored it.
    func testAMarkerThatDoesNotOpenIsNotIgnored() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0]
        var refused = subject.olderWrap
        refused.body = Data(count: 64)
        insert(refused)
        try await a.sync()
        try a.vault.ignoreSyncSetAsideRecords(using: .accepted)
        try a.write(#"UPDATE "sync_set_aside" SET "sealed" = x'00'"#)
        try await a.sync()
        XCTAssertEqual(subject.sends, [0, 0])
        XCTAssertEqual(try record(subject.name).body, refused.body)
    }

    /// B's version comes and cannot be applied here. What CloudKit then has instead is not replaced by the one before it, but
    /// by B, whose head lists that version.
    func testNothingGoesOverARecordThatFailsToApply() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
            try b.change(Self.one, to: "synthetic-third")
            try await b.sync()
            b.clock.advance(by: 3_600)
            try await b.sync()
            subject.logs[1].clear()
            try a.fail(subject.id)
            for _ in 0..<4 { try await a.sync() }
            XCTAssertEqual(try a.vault.syncApplyFailures().keys.sorted(), [subject.name.text])
            let status = try await a.status
            XCTAssertEqual(status.repairCount, 0, "\(how)")
            damage(subject, how)
            // What has to be written to the item's row ends the pass.
            for _ in 0..<4 { try? await a.sync() }
            XCTAssertEqual(subject.sends, [0, 0], "\(how)")
            try a.repair(subject.id)
            try await assertSame(macs, ["\(Self.one) = synthetic-third, ask"], "\(how)")
            // After a deletion A still has the staged one, which applies now.
            XCTAssertEqual(subject.sends, how == .deleted ? [1, 0] : [0, 1], "\(how)")
        }
    }

    /// A record that only an update reads, or of an epoch that the chain may still bring, is kept staged, and is not known to
    /// be gone for a deletion that comes after it.
    func testNothingGoesOverAStagedRecord() async throws {
        let kinds: [(String, (inout SyncFetchedRecord) -> Void)] = [
            ("newer format", { $0.formatVersion = 2 }), ("later epoch", { $0.epoch = 9 })
        ]
        let damages: [Damage?] = [nil, .deleted, .rolledBack, .olderWrap]
        for (what, change) in kinds {
            for how in damages {
                try await startOver()
                let subject = try await subject("A", "B")
                var staged = subject.olderWrap
                change(&staged)
                insert(staged)
                for mac in subject.macs { try await mac.coordinator.refresh() }
                XCTAssertEqual(try subject.macs[0].stagedItems, [subject.name.text], what)
                if let how { damage(subject, how) }
                guard let how, how != .deleted else {
                    try await assertNoRepair(subject, by: subject.macs, "\(what), \(String(describing: how))")
                    continue
                }
                // The server has given up the staged one for an older one, which is damage like any other.
                for _ in 0..<2 { for mac in subject.macs { try await mac.sync() } }
                XCTAssertEqual(subject.sends, [1, 0], "\(what), \(how)")
            }
        }
    }

    /// The other side of an open conflict was the last that CloudKit had under the name. This Mac's own does not cover it.
    func testNothingGoesOverTheOtherSideOfAConflict() async throws {
        for how in [Damage.deleted, .rolledBack] {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
            insert(try await b.item(subject.id, [(b, 1)], Self.one, "synthetic-side", epoch: 2))
            try await a.coordinator.refresh()
            XCTAssertEqual(try a.vault.syncConflicts().map(\.itemID), [subject.id])
            damage(subject, how)
            try await assertNoRepair(subject, by: [a], "\(how)")
            try a.decide(.keepThisMacs)
            try await assertSame(macs, Self.shown, "\(how)")
        }
    }

    // MARK: What goes itself, or is another member's

    /// The item's next version had no answer. It goes again, and the version before it never does.
    func testAnUnconfirmedVersionGoesItself() async throws {
        for how in Damage.allCases {
            for isSaved in [false, true] {
                try await startOver()
                let subject = try await subject("A", "B"), a = subject.macs[0], what = "\(how), saved: \(isSaved)"
                try a.change(Self.one, to: "synthetic-third")
                a.transport.failNext(.send, with: .timedOut, after: isSaved ? 1 : 0)
                try await a.send()
                damage(subject, how)
                try await a.coordinator.refresh()
                let status = try await a.status
                XCTAssertEqual([status.waitingCount, status.repairCount], [1, 0], what)
                for _ in 0..<3 { try await a.sync() }
                let sent = try await sent(subject, by: a, subject.logs[0])
                XCTAssertFalse(sent.isEmpty, what)
                XCTAssertFalse(sent.contains(subject.digest), what)
                try await assertSame(subject.macs, ["\(Self.one) = synthetic-third, ask"], what)
            }
        }
    }

    /// B's head lists a version that A has not received, because the server returns an older one instead. A's would bring
    /// back what B replaced, so B repairs it.
    func testAVersionThatAnotherMembersHeadListsIsLeftToThatMember() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
            try b.change(Self.one, to: "synthetic-third")
            try await b.sync()
            b.clock.advance(by: 3_600)
            try await b.sync()
            subject.logs[1].clear()
            damage(subject, how)
            try await assertNoRepair(subject, by: [a], "\(how)")
            try await b.sync()
            XCTAssertEqual(subject.sends, [0, 1], "\(how)")
            try await assertSame(macs, ["\(Self.one) = synthetic-third, ask"], "\(how)")
            XCTAssertEqual(subject.sends, [0, 1], "\(how)")
        }
    }

    /// Nothing says that B has a later version, so A repairs its own. B's takes its place again, and that is the end of it.
    func testARepairOfAnOlderVersionGivesWayToTheNewerOne() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], b = macs[1]
            server.withhold(from: "A") { $0.hasPrefix("h_") }
            try b.change(Self.one, to: "synthetic-third")
            try await b.sync()
            damage(subject, how)
            subject.logs[1].clear()
            for _ in 0..<4 {
                try await a.sync()
                try await b.sync()
                advance(macs, by: 3_600)
            }
            XCTAssertLessThanOrEqual(subject.sends[0], 1, "\(how)")
            XCTAssertEqual(subject.sends[1], 1, "\(how)")
            server.release(to: "A")
            try await assertSame(macs, ["\(Self.one) = synthetic-third, ask"], "\(how)")
        }
    }

    /// A member that puts an older version back, sealed anew under the newest epoch, brings nothing back.
    func testAMemberThatRollsARecordBackChangesNothing() async throws {
        let subject = try await subject("A", "B"), macs = subject.macs, first = try await onServer(subject.id, for: macs[0])
        XCTAssertEqual(first?.digest, subject.digest)
        insert(subject.older)
        let opened = try await onServer(subject.id, for: macs[0]), older = try XCTUnwrap(opened)
        insert(try await macs[1].sealed(older, epoch: 2))
        for _ in 0..<3 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(subject.sends, [1, 0])
        try await assertWhole(subject)
        try await assertSame(macs, Self.shown)
    }

    /// A frozen Mac repairs nothing, and nor does one whose last fetch was not complete.
    func testAFrozenMacRepairsNothing() async throws {
        for how in Damage.allCases {
            try await startOver()
            let subject = try await subject("A", "B"), a = subject.macs[0], b = subject.macs[1]
            let counter = try XCTUnwrap(b.keptHead(a.admission)).counter
            insert(try await a.head(counter + 1, at: 1, digest: Mac.digest("other")))
            damage(subject, how)
            try await b.coordinator.refresh()
            let isFrozen = await b.coordinator.isFrozen
            XCTAssertTrue(isFrozen)
            try await assertNoRepair(subject, by: [b], "\(how)")
            b.transport.failNext(.fetch, with: .other, after: 1)
            insert(try await a.head(counter + 2))
            await assertThrows(SyncTransportError.other) { try await b.coordinator.refresh() }
            try await b.send()
            XCTAssertEqual(subject.sends, [0, 0], "\(how)")
            try await b.sync()
            XCTAssertEqual(subject.sends, [0, 1], "\(how)")
            try await assertWhole(subject, "\(how)")
        }
    }

    /// After a choice at a fork this Mac may have recorded an epoch that the chain does not have. A copy under the newest
    /// one is no older one then, and a version of a later epoch would be taken by nobody.
    func testAnEpochThatTheChainDoesNotHaveIsNoDamage() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0], now = a.clock.now()
        func due(under epoch: UInt32) throws -> Int { try a.vault.syncRepairs(under: epoch, except: [], at: now).waitingCount }
        damage(subject, .olderWrap)
        try await a.coordinator.refresh()
        XCTAssertEqual(try [due(under: 1), due(under: 2)], [0, 1])
        try await a.send()
        try a.change(Self.one, to: "synthetic-third")
        try await a.sync()
        damage(subject, .deleted)
        try await a.coordinator.refresh()
        XCTAssertEqual(try [due(under: 1), due(under: 2)], [0, 1])
    }

    /// A row that does not open stops only its own repair.
    func testADamagedRowStopsNoOtherRepair() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        let ids = try ["ONE", "TWO"].map { try a.create("SYNTHETIC-\($0)") }
        try await assertSame(macs)
        let log = try await a.logged()
        for id in ids { server.deleteRecord(named: SyncRecordName.item(id).text, in: Mac.libraryID) }
        try await a.coordinator.refresh()
        let sealed = try a.damage(ids[0])
        try await a.send()
        XCTAssertEqual(log.items, [[.item(ids[1])]])
        try a.restore(ids[0], sealed)
        try await a.sync()
        XCTAssertEqual(log.items, [[.item(ids[1])], [.item(ids[0])]])
        try await assertSame(macs)
    }

    /// B's credential is held because of its name, and CloudKit loses its record meanwhile. However it is saved here later,
    /// this Mac knows that the record is gone and creates it, once.
    func testTheRecordOfAHeldVersionThatIsGoneIsCreated() async throws {
        for (what, choice) in [("released", nil), ("both", .keepBoth), ("renamed", .rename("SYNTHETIC-RENAMED"))] as [(String, SyncCollisionChoice?)] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            try a.create(Self.one, "synthetic-a")
            let id = try b.create(Self.one, "synthetic-b"), name = SyncRecordName.item(id)
            try await b.sync()
            try await a.sync()
            XCTAssertEqual(try a.vault.syncCollisions().map(\.itemID), [id], what)
            let log = try await a.logged()
            server.deleteRecord(named: name.text, in: Mac.libraryID)
            try await a.coordinator.refresh()
            if let choice {
                let collision = try XCTUnwrap(a.vault.syncCollisions().first)
                try a.vault.resolveSyncCollision(itemID: id, digest: collision.digest, choice: choice, renameSuffix: { "(\($0))" }, using: .accepted)
            } else {
                let credential = try XCTUnwrap(a.vault.listTextCredentials().first)
                _ = try a.vault.updateTextCredential(id: credential.id, expectedTag: credential.rowTag,
                                                     .init(name: "SYNTHETIC-OTHER", value: "synthetic-a"), using: .accepted)
            }
            for _ in 0..<2 { try await a.sync() }
            XCTAssertEqual(try a.vault.syncCollisions().count, 0, what)
            XCTAssertEqual(log.items.flatMap { $0 }.count { $0 == name }, 1, what)
            XCTAssertEqual(try record(name).epoch, 1, what)
            // C has never seen it, and gets it from A.
            try await c.sync()
            XCTAssertTrue(try c.credentials.contains { $0.contains("synthetic-b") }, what)
        }
    }
}
