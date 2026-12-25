import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What becomes of each record of a batch (credential-sync spec → Transport seam).
extension SyncSendTests {
    /// The version is confirmed with the record as CloudKit has it, which is what the next save replaces.
    func testASavedVersionIsConfirmed() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], log = try await a.logged()
        let id = try a.create("SYNTHETIC-ONE")
        for (index, value) in ["synthetic-value", "synthetic-second", "synthetic-third"].enumerated() {
            if index > 0 { try a.change("SYNTHETIC-ONE", to: value) }
            try await a.send()
            let there = try record(.item(id)), known = try XCTUnwrap(a.vault.syncServerRecord(itemID: id))
            XCTAssertEqual(known.systemFields, there.systemFields)
            XCTAssertEqual(known.wrapEpoch, 1)
            XCTAssertTrue(try a.isIdle)
        }
        XCTAssertEqual(log.items, Array(repeating: [.item(id)], count: 3))
        XCTAssertEqual(log.reads, [])
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-ONE = synthetic-third, ask"])
    }

    /// These end the cycle, the status says why, and nothing goes before a scheduled fetch has succeeded.
    func testWhatEndsTheCycle() async throws {
        let errors: [SyncTransportError] = [.quotaExceeded, .zoneMissing, .accountUnavailable, .notResponding]
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        for (index, error) in errors.enumerated() {
            try a.create("SYNTHETIC-\(index)")
            try a.create("SYNTHETIC-LARGE \(index)", large())
            try a.vault.createCredentialGroup("SYNTHETIC-GROUP \(index)", using: .accepted)
            log.clear()
            a.transport.failNext(.send, with: error)
            try await a.send()
            XCTAssertEqual(log.batches.count, 1, "\(error)")
            var status = try await a.status
            XCTAssertEqual(status.isOverQuota, error == .quotaExceeded, "\(error)")
            XCTAssertEqual(status.fetchFailure, error == .quotaExceeded ? nil : error, "\(error)")
            XCTAssertEqual(status.waitingCount, 3, "\(error)")
            XCTAssertEqual(status.notSynced, [:], "\(error)")
            try await assertNothingGoes(a, log, "\(error)")
            if error == .quotaExceeded {
                // The fetch before a send says nothing about the storage.
                try await a.coordinator.refresh(beforeSend: true)
                try await assertNothingGoes(a, log, "\(error)")
            }
            try await a.sync()
            status = try await a.status
            XCTAssertFalse(status.isOverQuota, "\(error)")
            XCTAssertNil(status.fetchFailure, "\(error)")
            XCTAssertTrue(try a.isIdle, "\(error)")
        }
        try await assertSame(macs)
    }

    /// CloudKit's retry-after, or a missing network, ends the cycle and holds back every call. What was in the batch goes
    /// at the wait's end, without another fetch.
    func testAWaitHoldsTheCycleAndEveryOtherCall() async throws {
        let cases: [(error: SyncTransportError, wait: TimeInterval)] = [
            (.rateLimited(retryAfter: 120), 120), (.rateLimited(retryAfter: nil), 30), (.networkUnavailable, 30),
            // Without any wait, the same batch would go again and again.
            (.rateLimited(retryAfter: 0), 1)
        ]
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        for (index, item) in cases.enumerated() {
            let (error, wait) = item
            try a.create("SYNTHETIC-\(index)")
            log.clear()
            a.transport.failNext(.send, with: error)
            try await a.send()
            XCTAssertEqual(log.batches.count, 1, "\(error)")
            var next = await a.coordinator.nextSend
            XCTAssertEqual(next, a.clock.now(), "\(error)")
            a.clock.advance(by: wait - 1)
            try await assertNothingGoes(a, log, "\(error)")
            next = await a.coordinator.nextSend
            XCTAssertNotNil(next, "\(error)")
            await assertThrows(SyncHeldBack(reason: error)) { try await a.coordinator.refresh() }
            let signed = a.identity.approvals
            await assertThrows(error) { try await a.rotate() }
            XCTAssertEqual(a.identity.approvals, signed)
            XCTAssertNil(try a.stored, "\(error)")
            XCTAssertEqual(log.batches, [], "\(error)")
            a.clock.advance(by: 1)
            try await a.send()
            XCTAssertTrue(try a.isIdle, "\(error)")
            next = await a.coordinator.nextSend
            // Only the head waits for its minute.
            XCTAssertNotEqual(next, a.clock.now(), "\(error)")
        }
        try await assertSame(macs)
    }

    /// A Mac that joins says the reason of a wait at once, and does not scan.
    func testAWaitHoldsAJoin() async throws {
        let a = try await library("A", "B")[0], c = try mac("C")
        _ = try await a.add(c)
        try c.begin()
        let join = { try await c.coordinator.join(transcript: Mac.transcript("C"), addedBy: a.card) }
        c.transport.failNext(.scanZone, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable, join)
        c.transport.failNext(.scanZone, with: .other)
        await assertThrows(SyncTransportError.networkUnavailable, join)
        c.clock.advance(by: SyncTransportWait.standard)
        await assertThrows(SyncTransportError.other, join)
        let answer = try await join()
        XCTAssertEqual(answer, .joined)
    }

    /// Nor does a founder ask for its zone before the wait's end.
    func testAWaitHoldsAFounding() async throws {
        let a = try mac("A")
        try a.begin()
        let grant = try await a.grant(.found(a.member)), found = { try await a.coordinator.found(a.member, approvedBy: grant) }
        a.transport.failNext(.createZone, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable, found)
        a.transport.failNext(.createZone, with: .other)
        await assertThrows(SyncTransportError.networkUnavailable, found)
        a.clock.advance(by: SyncTransportWait.standard)
        await assertThrows(SyncTransportError.other, found)
        _ = try await found()
    }

    /// A wait that begins during an append ends what is known no more than any other: only a read that has failed does.
    func testAWaitDuringAnAppendKeepsTheLastFetch() async throws {
        let a = try await library("A", "B")[0]
        _ = try await a.logged()
        a.transport.failNext(.send, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await a.rotate() }
        await assertThrows(SyncTransportError.networkUnavailable) { try await a.coordinator.finishAppend() }
        let isApplied = await a.coordinator.isApplied
        XCTAssertTrue(isApplied)
        a.clock.advance(by: SyncTransportWait.standard)
        let statement = try await a.coordinator.finishAppend()
        XCTAssertNotNil(statement)
    }

    /// A shorter wait never ends a longer one.
    func testTheLongestWaitCounts() {
        let wait = SyncTransportWait(), start = Date(timeIntervalSince1970: 1_800_000_000)
        wait.note(SyncTransportError.rateLimited(retryAfter: 120), at: start)
        wait.note(SyncTransportError.networkUnavailable, at: start + 10)
        XCTAssertEqual(wait.reason(at: start + 119), .rateLimited(retryAfter: 120))
        XCTAssertNil(wait.reason(at: start + 120))
        wait.note(SyncTransportError.timedOut, at: start + 120)
        XCTAssertNil(wait.reason(at: start + 120))
        wait.note(SyncTransportError.networkUnavailable, at: start + 121)
        XCTAssertEqual(wait.end, start + 151)
    }

    /// CloudKit's time counts, however long. What is no time, or less than a second, does not end the wait at once.
    func testEveryWaitTakesTime() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for (asked, expected) in [(0, 1), (-120, 1), (0.5, 1), (86_400, 86_400), (.nan, 30), (.infinity, 30), (-.infinity, 30)]
            as [(TimeInterval, TimeInterval)] {
            let wait = SyncTransportWait()
            wait.note(SyncTransportError.rateLimited(retryAfter: asked), at: start)
            XCTAssertEqual(wait.end, start + expected, "\(asked)")
        }
    }

    /// CloudKit no longer has the record that a save was to replace: the same version creates it. Neither an earlier fetch
    /// that said so nor one that did not makes a difference, and nor does a record that was set aside there.
    func testARecordThatIsGoneIsCreatedAgain() async throws {
        for (isTold, isSetAside) in [(true, false), (false, false), (false, true)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], id = try a.create("SYNTHETIC-ONE"), name = SyncRecordName.item(id)
            try await assertSame(macs)
            let log = try await a.logged()
            if isSetAside {
                var broken = try record(name)
                broken.body = Data(count: 64)
                insert(broken)
                try await a.coordinator.refresh()
                XCTAssertEqual(try a.vault.ignoreSyncSetAsideRecords(using: .accepted), [name.text])
            }
            if !isTold { server.withhold(from: "A") { $0 == name.text } }
            server.deleteRecord(named: name.text, in: Mac.libraryID)
            try await a.coordinator.refresh()
            XCTAssertEqual(try a.credentials, ["SYNTHETIC-ONE = synthetic-value, ask"], "a deletion in CloudKit deletes nothing here")
            server.release(to: "A")
            try a.change("SYNTHETIC-ONE", to: "synthetic-second")
            log.clear()
            try await a.send()
            let expected: [Bool] = isTold ? [false] : [true, false]
            XCTAssertEqual(log.batches.compactMap { $0.saves.first { $0.name == name } }.map { $0.systemFields != nil }, expected)
            XCTAssertEqual(try a.setAside, [])
            XCTAssertTrue(try a.isIdle)
            try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-second, ask"])
        }
    }

    /// A batch that CloudKit refuses for its size goes in halves, down to one record. That one is not synced, the status
    /// says so, and neither a fetch nor a relaunch offers it again. The others go.
    func testABatchThatIsTooLargeIsHalved() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        var log = try await a.logged()
        for index in 0..<10 { try a.create("SYNTHETIC-\(index)", String(repeating: "v", count: 1 + index * 5_000)) }
        let refused = try name(a, "SYNTHETIC-4")
        func refuseOften() {
            let transport = a.transport!
            log.onSend { batch in
                let isRefused = batch.saves.count > 4 || batch.saves.contains { $0.name == refused }
                if isRefused { transport.failNext(.send, with: .tooLarge) }
            }
        }
        refuseOften()
        try await a.send()
        XCTAssertEqual(log.items.prefix(2).map(\.count), [10, 5])
        // Once it is found, the rest goes together again.
        let alone = try XCTUnwrap(log.items.firstIndex(of: [refused]))
        XCTAssertGreaterThan(log.items[alone + 1].count, 1)
        XCTAssertEqual(log.items.count { $0 == [refused] }, 1)
        XCTAssertEqual(server.records(in: Mac.libraryID).count { $0.type == .item }, 9)
        for step in 0..<3 {
            let status = try await a.status
            XCTAssertEqual(status.notSynced, [try XCTUnwrap(a.credentialID(try a.item("SYNTHETIC-4"))): .refused])
            XCTAssertEqual([status.waitingCount, status.confirmedCount, status.itemCount], [1, 9, 10])
            if step == 0 {
                try await a.sync()
            } else {
                log = try await a.logged()
            }
            refuseOften()
            log.clear()
            try await a.send()
            XCTAssertEqual(log.items, [])
        }
        try a.create("SYNTHETIC-10")
        try await a.send()
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.credentials.count, 10)
    }

    /// Without an answer CloudKit may have the version or not. It is not sent again before the next scheduled fetch,
    /// which confirms it, or else it goes once more. The others are not held up.
    func testAnUnansweredVersionGoesAfterTheNextScheduledFetch() async throws {
        for error in [SyncTransportError.timedOut, .cancelled, .other] {
            for isSaved in [false, true] {
                try await startOver()
                let macs = try await library("A", "B"), a = macs[0], log = try await a.logged(), what = "\(error), saved: \(isSaved)"
                let id = try a.create("SYNTHETIC-ONE")
                a.transport.failNext(.send, with: error, after: isSaved ? 1 : 0)
                try await a.send()
                XCTAssertEqual(log.items, [[.item(id)]], what)
                let status = try await a.status
                XCTAssertEqual(status.notSynced.map(\.value), error == .timedOut ? [.timedOut] : [], what)
                XCTAssertEqual(status.waitingCount, 1, what)
                try a.create("SYNTHETIC-TWO")
                try await a.coordinator.refresh(beforeSend: true)
                log.clear()
                try await a.send()
                XCTAssertEqual(log.items, [[try name(a, "SYNTHETIC-TWO")]], what)
                log.clear()
                try await a.sync()
                XCTAssertEqual(log.items, isSaved ? [] : [[.item(id)]], what)
                try await assertSame(macs, ["SYNTHETIC-ONE = synthetic-value, ask", "SYNTHETIC-TWO = synthetic-value, ask"], what)
            }
        }
    }

    /// Every fetch puts the scheduled one off, so a Mac on which something changes all the time might never have one. The
    /// fetch before a send stands in for it after five minutes.
    func testChangesThatKeepComingHoldNoVersionBack() async throws {
        let a = try await library("A", "B")[0], log = try await a.logged(), id = try a.create("SYNTHETIC-ONE")
        a.transport.failNext(.send, with: .timedOut)
        try await a.send()
        for step in 1...3 {
            a.clock.advance(by: step < 3 ? 149 : 2)
            log.clear()
            try a.create("SYNTHETIC-OTHER \(step)")
            try await a.coordinator.refresh(beforeSend: true)
            try await a.send()
            XCTAssertEqual(log.items.flatMap { $0 }.contains(.item(id)), step == 3, "\(step)")
        }
        XCTAssertTrue(try a.isIdle)
        // The next five minutes start now.
        a.transport.failNext(.send, with: .timedOut)
        try a.change("SYNTHETIC-ONE", to: "synthetic-second")
        try await a.send()
        a.clock.advance(by: 299)
        try await a.coordinator.refresh(beforeSend: true)
        try await a.send()
        XCTAssertFalse(try a.isIdle)
    }

    /// The status speaks of the version that waits, not of one that a fetch has confirmed since.
    func testAConfirmedVersionIsNotLate() async throws {
        let a = try await library("A", "B")[0]
        _ = try await a.logged()
        let id = try a.create("SYNTHETIC-ONE")
        a.transport.failNext(.send, with: .timedOut, after: 1)
        try await a.send()
        var status = try await a.status
        XCTAssertEqual(status.notSynced.map(\.value), [.timedOut])
        try await a.coordinator.refresh()
        try a.change("SYNTHETIC-ONE", to: "synthetic-second")
        status = try await a.status
        XCTAssertEqual(status.waitingCount, 1)
        XCTAssertEqual(status.notSynced, [:])
        // The next one is late in its own right.
        a.transport.failNext(.send, with: .timedOut)
        try await a.send()
        status = try await a.status
        XCTAssertEqual(status.notSynced, [try XCTUnwrap(a.credentialID(id)): .timedOut])
    }

    /// The records that were reported before a send ended keep their answers.
    func testAnAnswerBeforeTheEndCounts() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        for index in 0..<4 { try a.create("SYNTHETIC-\(index)") }
        // CloudKit saved three of the four and told of two.
        a.transport.failNext(.send, with: .timedOut, after: 3, reporting: 2)
        try await a.send()
        XCTAssertEqual(log.items.count, 1)
        let status = try await a.status
        XCTAssertEqual([status.waitingCount, status.confirmedCount, status.notSynced.count], [2, 2, 2])
        log.clear()
        try await a.sync()
        XCTAssertEqual(log.items.map(\.count), [1])
        try await assertSame(macs)
    }

    /// What the storage cannot take of one answer concerns that record alone.
    func testAnAnswerThatCannotBeStoredStopsNothingElse() async throws {
        let macs = try await library("A", "B"), a = macs[0], log = try await a.logged()
        let bad = try a.create("SYNTHETIC-BAD"), good = try a.create("SYNTHETIC-GOOD")
        log.onSend { [vault = a.vault] batch in
            guard batch.saves.contains(where: { $0.name == .item(bad) }) else { return }
            try? vault.store.db.write {
                try $0.execute(sql: """
                    CREATE TRIGGER IF NOT EXISTS "synthetic" BEFORE UPDATE ON "sync_records"
                    WHEN NEW."item_id" = x'\(bad.rawValue.map { String(format: "%02x", $0) }.joined())'
                    BEGIN SELECT RAISE(ABORT, 'synthetic'); END
                    """)
            }
        }
        try await a.send()
        XCTAssertEqual(log.items.map(Set.init), [[.item(bad), .item(good)]])
        XCTAssertEqual(try a.vault.syncOutboundStatus(writer: a.identity.deviceID).waiting, [bad])
        log.onSend(nil)
        try a.write(#"DROP TRIGGER "synthetic""#)
        try await assertSame(macs)
    }
}
