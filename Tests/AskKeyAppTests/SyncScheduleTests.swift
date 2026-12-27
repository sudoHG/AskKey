import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// When a member fetches, how long a fetch may take, and the purge that waits for one (credential-sync spec → Sending →
/// Schedule, Slow fetches; Local storage → Purge). Every wait is on the manual clock. Synthetic values only.
final class SyncScheduleTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// The deadline of each fetch and scan, in order.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var limits: [Duration] = []
        var given: [Duration] { lock.withLock { limits } }
        var count: Int { given.count }
        func note(_ limit: Duration) { lock.withLock { limits.append(limit) } }
    }

    private let standard: Duration = .seconds(600)

    /// Records the reads of the Mac from here on.
    private func observed(_ mac: Mac) async throws -> Reads {
        let reads = Reads()
        try await mac.relaunch { SyncObservedReads(base: $0, starting: { reads.note($0) }) }
        return reads
    }

    /// B of a library with A, its schedule and what it reads.
    private func scheduled() async throws -> (a: Mac, b: Mac, schedule: SyncSchedule, reads: Reads) {
        let macs = try await library("A", "B"), b = macs[1], reads = try await observed(b)
        return (macs[0], b, SyncSchedule(b.coordinator, vault: b.vault, clock: b.clock), reads)
    }

    /// Waits until `count` fetches have started and the last one has ended, and says in how many seconds the next one starts.
    private func wait(_ schedule: SyncSchedule, _ mac: Mac, for count: Int, _ reads: Reads, line: UInt = #line) async throws -> TimeInterval? {
        try await until("fetch \(count) has started", line: line) { reads.count >= count }
        try await until("the next fetch is planned", line: line) { await schedule.next != nil }
        XCTAssertEqual(reads.count, count, line: line)
        return await next(schedule, mac)
    }

    /// The same for the wait alone, while no fetch runs.
    private func next(_ schedule: SyncSchedule, _ mac: Mac) async -> TimeInterval? {
        await schedule.next.map { $0.timeIntervalSince(mac.clock.now()) }
    }

    /// Returns once the tasks started before it have reached the schedule: each runs on the main actor up to its call, and
    /// the schedule takes the calls in order.
    private func arrive(_ schedule: SyncSchedule) async {
        for _ in 0..<20 { await Task.yield() }
        _ = await schedule.next
    }

    // MARK: Triggers

    /// Each trigger fetches at once, and five minutes after the last fetch the next one starts by itself.
    func testEachTriggerAndEveryFiveMinutesFetch() async throws {
        let (_, b, schedule, reads) = try await scheduled()
        let triggers: [(String, () async -> Void)] = [
            ("launch", { await schedule.appLaunched() }), ("wake", { await schedule.macWoke() }),
            ("unlock", { await schedule.screenUnlocked() }), ("window", { await schedule.managementWindowOpened() }),
            ("hint", { await schedule.syncHintReceived() })
        ]
        var next = await self.next(schedule, b)
        XCTAssertNil(next)
        for (index, trigger) in triggers.enumerated() {
            await trigger.1()
            next = try await wait(schedule, b, for: index + 1, reads)
            XCTAssertEqual(next, 300, trigger.0)
            b.clock.advance(by: 100)
        }
        for count in 6...7 {
            b.clock.advance(by: 199)
            next = await self.next(schedule, b)
            XCTAssertEqual(next, count == 6 ? 1 : 101)
            b.clock.advance(by: count == 6 ? 1 : 101)
            next = try await wait(schedule, b, for: count, reads)
            XCTAssertEqual(next, 300)
        }
        XCTAssertEqual(reads.given, Array(repeating: standard, count: 7))
    }

    /// One fetch at a time: what asks while one runs is answered by it. Only a hint is not, because that fetch may have
    /// read past the change it is about.
    func testAFetchAnswersWhatAsksWhileItRuns() async throws {
        for hasHint in [false, true] {
            try await startOver()
            let (_, b, schedule, reads) = try await scheduled()
            let hold = b.transport.holdNext(.fetch)
            await schedule.appLaunched()
            await hold.reached()
            await schedule.macWoke()
            await schedule.screenUnlocked()
            await schedule.managementWindowOpened()
            let sends = [Task { try await schedule.fetchBeforeSend() }, Task { try await schedule.fetchBeforeSend() }]
            await arrive(schedule)
            if hasHint { await schedule.syncHintReceived() }
            await hold.release()
            for send in sends { try await send.value }
            let next = try await wait(schedule, b, for: hasHint ? 2 : 1, reads)
            XCTAssertEqual(next, 300)
        }
    }

    /// Hints come in bursts, and one fetch every ten seconds answers them. Any other fetch answers those that wait.
    func testHintsAreAnsweredAtMostEveryTenSeconds() async throws {
        let (_, b, schedule, reads) = try await scheduled()
        for _ in 0..<3 { await schedule.syncHintReceived() }
        var next = try await wait(schedule, b, for: 1, reads)
        for _ in 0..<3 { await schedule.syncHintReceived() }
        next = await self.next(schedule, b)
        XCTAssertEqual(next, 10)
        b.clock.advance(by: 4)
        await schedule.syncHintReceived()
        next = await self.next(schedule, b)
        XCTAssertEqual(next, 6)
        b.clock.advance(by: 6)
        next = try await wait(schedule, b, for: 2, reads)
        XCTAssertEqual(next, 300)

        b.clock.advance(by: 3)
        await schedule.syncHintReceived()
        await schedule.macWoke()
        next = try await wait(schedule, b, for: 3, reads)
        XCTAssertEqual(next, 300, "the wake answered the hint")
        b.clock.advance(by: 1)
        await schedule.syncHintReceived()
        next = await self.next(schedule, b)
        XCTAssertEqual(next, 9, "ten seconds after the fetch that answered the last one")
        b.clock.advance(by: 9)
        next = try await wait(schedule, b, for: 4, reads)
        b.clock.advance(by: 20)
        await schedule.syncHintReceived()
        next = try await wait(schedule, b, for: 5, reads)
        XCTAssertEqual(next, 300, "at once")
    }

    /// It calls when there may be another status: after each fetch, also one that failed, after each batch and each send
    /// cycle, and after each change here, but not for a fetch that a wait holds back.
    func testItCallsWhenTheStatusMayHaveChanged() async throws {
        let b = try await library("A", "B")[1], calls = OSAllocatedUnfairLock(initialState: 0)
        let schedule = SyncSchedule(b.coordinator, vault: b.vault, clock: b.clock) { calls.withLock { $0 += 1 } }
        func expect(_ count: Int, _ what: String, line: UInt = #line) async throws {
            try await until(what, line: line) { calls.withLock { $0 } >= count }
            await arrive(schedule)
            XCTAssertEqual(calls.withLock { $0 }, count, what, line: line)
        }
        await schedule.appLaunched()
        try await expect(3, "a fetch and its cycle with a batch")
        let hold = b.transport.holdNext(.fetch)
        try b.create("SYNTHETIC-NEW")
        await hold.reached()
        try await expect(4, "a change, before its fetch has ended")
        await hold.release()
        try await expect(7, "that fetch and its cycle with a batch")
        b.transport.failNext(.fetch, with: .rateLimited(retryAfter: 120))
        await schedule.macWoke()
        try await expect(8, "a fetch that failed")
        try b.create("SYNTHETIC-LATER")
        try await expect(9, "a change, and not the fetch that is held back")
        await schedule.stop()
    }

    // MARK: Waits that CloudKit or the network asks for

    /// Nothing fetches before the wait is over, also when it is longer than the five minutes. What asked meanwhile is
    /// answered at its end, and a send is told the reason at once.
    func testNothingFetchesBeforeTheWaitIsOver() async throws {
        let cases: [(error: SyncTransportError, wait: TimeInterval)] = [
            (.rateLimited(retryAfter: 120), 120), (.rateLimited(retryAfter: 900), 900), (.rateLimited(retryAfter: nil), 30),
            (.networkUnavailable, 30)
        ]
        let (_, b, schedule, reads) = try await scheduled()
        var count = 0
        for (error, wait) in cases {
            b.transport.failNext(.fetch, with: error)
            await schedule.macWoke()
            count += 1
            var next = try await self.wait(schedule, b, for: count, reads)
            XCTAssertEqual(next, max(wait, 300), "\(error)")
            await schedule.macWoke()
            await schedule.syncHintReceived()
            await schedule.managementWindowOpened()
            next = await self.next(schedule, b)
            XCTAssertEqual(next, wait, "\(error)")
            b.clock.advance(by: wait - 1)
            await assertThrows(error) { try await schedule.fetchBeforeSend() }
            XCTAssertEqual(reads.count, count, "\(error)")
            b.clock.advance(by: 1)
            count += 1
            next = try await self.wait(schedule, b, for: count, reads)
            XCTAssertEqual(next, 300, "\(error)")
            try await schedule.fetchBeforeSend()
            count += 1
            b.clock.advance(by: 10)
        }
        // Another failure asks for no wait.
        b.transport.failNext(.fetch, with: .other)
        await schedule.macWoke()
        _ = try await wait(schedule, b, for: count + 1, reads)
        await schedule.macWoke()
        let next = try await wait(schedule, b, for: count + 2, reads)
        XCTAssertEqual(next, 300)
    }

    // MARK: Slow fetches

    /// Twice the time after each timeout that brought no page, up to an hour. A committed page, or a fetch that ends, goes
    /// back to the standard deadline, and any other failure changes nothing.
    func testATimeoutWithoutAPageDoublesTheNextDeadline() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], reads = try await observed(b)
        var expected: [Int] = []
        func fetch(_ error: SyncTransportError?, after pages: Int = 0, beforeSend: Bool = false, within limit: Int,
                   line: UInt = #line) async throws {
            if let error { b.transport.failNext(.fetch, with: error, after: pages) }
            var thrown: (any Error)?
            do { try await b.coordinator.refresh(beforeSend: beforeSend) } catch { thrown = error }
            XCTAssertEqual(thrown as? SyncTransportError, error, line: line)
            expected.append(limit)
            XCTAssertEqual(reads.given, expected.map { Duration.seconds($0) }, line: line)
            if error == .networkUnavailable { b.clock.advance(by: SyncTransportWait.standard) }
        }
        for limit in [600, 1_200, 2_400, 3_600] {
            try await fetch(.networkUnavailable, within: limit)
            try await fetch(.timedOut, within: limit)
        }
        var isSlow = try await b.coordinator.status.isSlow
        XCTAssertTrue(isSlow)
        try await fetch(.networkUnavailable, within: 3_600)
        try await fetch(.timedOut, beforeSend: true, within: 600)
        try await fetch(.networkUnavailable, within: 3_600)
        insert(try await a.item(Mac.id("item"), [(a, 1)], "SYNTHETIC-ONE"))
        try await fetch(.timedOut, after: 1, within: 3_600)
        isSlow = try await b.coordinator.status.isSlow
        XCTAssertFalse(isSlow)
        try await fetch(.timedOut, beforeSend: true, within: 600)
        try await fetch(nil, within: 1_200)
        try await fetch(nil, within: 600)
    }

    /// A joining Mac reads the zone by a scan, which can be as slow.
    func testAJoiningScanGetsLongerToo() async throws {
        let a = try await library("A")[0], b = try mac("B")
        try await a.add(b)
        let reads = Reads()
        try b.begin { SyncObservedReads(base: $0, starting: { reads.note($0) }) }
        for _ in 0..<2 {
            b.transport.failNext(.scanZone, with: .timedOut)
            await assertThrows(SyncTransportError.timedOut) {
                try await b.coordinator.join(transcript: Mac.transcript("B"), addedBy: a.card)
            }
        }
        let joined = try await b.coordinator.join(transcript: Mac.transcript("B"), addedBy: a.card)
        XCTAssertEqual(joined, .joined)
        XCTAssertEqual(reads.given, [600, 1_200, 2_400].map { Duration.seconds($0) })
    }

    /// A scan starts over each time, so pages that arrived before its deadline shorten the next one's as little as its end
    /// does, and the read before a Leave gets as long. Once it is a member, a page goes back to the standard deadline.
    func testAPageShortensNoScan() async throws {
        let a = try await library("A")[0], b = try mac("B")
        try await a.add(b)
        let reads = Reads(), join = { try await b.coordinator.join(transcript: Mac.transcript("B"), addedBy: a.card) }
        try b.begin { SyncObservedReads(base: $0, starting: { reads.note($0) }) }
        b.transport.pageSize = 1
        b.transport.failNext(.scanZone, with: .timedOut, after: 1)
        await assertThrows(SyncTransportError.timedOut, join)
        for _ in 0..<2 {
            let answer = try await join()
            XCTAssertEqual(answer, .joined)
        }
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await b.coordinator.append { _ in nil } }
        XCTAssertEqual(reads.given, [600, 1_200, 1_200, 1_200].map { Duration.seconds($0) })
        try b.becomeMember()
        for _ in 0..<2 { try await b.coordinator.refresh() }
        XCTAssertEqual(reads.given.suffix(2), [1_200, 600].map { Duration.seconds($0) })
    }

    /// A send never waits for more than the standard deadline: it does not join a fetch that was given more, and its own
    /// is given that one. It does join any other.
    func testAFetchBeforeASendNeverTakesLonger() async throws {
        let (_, b, schedule, reads) = try await scheduled()
        b.transport.failNext(.fetch, with: .timedOut)
        await schedule.macWoke()
        _ = try await wait(schedule, b, for: 1, reads)
        let hold = b.transport.holdNext(.fetch)
        await schedule.macWoke()
        await hold.reached()
        await assertThrows(SyncTransportError.timedOut) { try await schedule.fetchBeforeSend() }
        await hold.release()
        _ = try await wait(schedule, b, for: 2, reads)

        b.transport.failNext(.fetch, with: .timedOut)
        await schedule.macWoke()
        _ = try await wait(schedule, b, for: 3, reads)
        let held = b.transport.holdNext(.fetch)
        let first = Task { try await schedule.fetchBeforeSend() }
        await held.reached()
        let second = Task { try await schedule.fetchBeforeSend() }
        await arrive(schedule)
        await held.release()
        try await first.value
        try await second.value
        XCTAssertEqual(reads.given, [600, 1_200, 600, 600].map { Duration.seconds($0) })
    }

    /// An append, such as the Remove of a lost Mac, ends a fetch that may take an hour. It waits for one with the standard
    /// deadline.
    func testAnAppendDoesNotWaitForASlowFetch() async throws {
        let b = try await library("A", "B")[1], coordinator = b.coordinator!
        for isSlow in [true, false] {
            if isSlow {
                b.transport.failNext(.fetch, with: .timedOut)
                await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
            }
            let hold = b.transport.holdNext(.fetch)
            let fetch = Task { try await coordinator.refresh() }
            await hold.reached()
            let append = Task { try await b.rotate() }
            if !isSlow {
                try await until("the append waits") { await !coordinator.waiting.isEmpty }
                await hold.release()
            }
            let statement = try await append.value, result = await fetch.result
            let tip = try await b.pass.chain.tip
            XCTAssertEqual(tip, statement)
            switch result {
            case .success: XCTAssertFalse(isSlow)
            case .failure(let error):
                XCTAssertTrue(isSlow)
                XCTAssertEqual(error as? SyncTransportError, .cancelled)
            }
        }
    }

    /// Before the first complete fetch it waits for that one: its own read has only the standard deadline, which was too
    /// short.
    func testAnAppendWaitsForASlowFirstFetch() async throws {
        let b = try await library("A", "B")[1]
        try await b.relaunch()
        let coordinator = b.coordinator!
        b.transport.failNext(.fetch, with: .timedOut)
        await assertThrows(SyncTransportError.timedOut) { try await coordinator.refresh() }
        let hold = b.transport.holdNext(.fetch)
        let fetch = Task { try await coordinator.refresh() }
        await hold.reached()
        let append = Task { try await b.rotate() }
        try await until("the append waits") { await !coordinator.waiting.isEmpty }
        await hold.release()
        try await fetch.value
        let statement = try await append.value, tip = try await b.pass.chain.tip
        XCTAssertEqual(tip, statement)
    }

    // MARK: The automatic purge

    /// Two credentials that A deleted, in B's Recycle Bin for longer than thirty days, and the schedule that B's purges ask.
    private func withExpired() async throws -> (a: Mac, b: Mac, schedule: SyncSchedule, reads: Reads) {
        let (a, b, schedule, reads) = try await scheduled()
        for name in ["first", "second"] {
            let content = try Mac.content("SYNTHETIC-\(name)", deletedAt: Date(timeIntervalSince1970: 1_000_000_000))
            insert(try await a.sealed(try a.version(Mac.id(name), [(a, 1)], content: content)))
        }
        try await b.coordinator.refresh()
        for name in ["first", "second"] {
            let id = try XCTUnwrap(b.credentialID(Mac.id(name)))
            try b.vault.store.writeSyncTables { try $0.startRecycleClock(credentialID: id, at: Date(timeIntervalSince1970: 1_000_000_000)) }
        }
        return (a, b, schedule, reads)
    }

    private let recycled: [String] = ["SYNTHETIC-first = synthetic-value, ask (deleted)", "SYNTHETIC-second = synthetic-value, ask (deleted)"]

    /// Either purge fetches and then purges, and what the fetch brings back from another Mac stays.
    func testAPurgeFetchesFirst() async throws {
        let (a, b, schedule, reads) = try await withExpired()
        XCTAssertEqual(try b.vault.purgeExpiredRecycledCredentials(), [])
        XCTAssertEqual(try b.credentials, recycled, "nothing runs yet")
        await schedule.appLaunched()
        _ = try await wait(schedule, b, for: 2, reads)
        XCTAssertEqual(try b.credentials, recycled, "a fetch alone purges nothing")

        insert(try await a.item(Mac.id("first"), [(a, 2)], "SYNTHETIC-first", "synthetic-restored"))
        XCTAssertEqual(try b.vault.purgeRecycledTextCredentials(olderThan: b.clock.now(), using: .accepted), [])
        try await until("one is purged") { try b.credentials.count == 1 }
        // The purge's own change is sent at once, and that may have started another read by now.
        XCTAssertGreaterThanOrEqual(reads.count, 3)
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-first = synthetic-restored, ask"])
    }

    /// A fetch that runs already may have read past a restoration. The purges wait for it and share the next one; while it
    /// may take an hour, they purge nothing.
    func testAPurgeUsesOnlyAFetchThatStartsAfterIt() async throws {
        let (a, b, schedule, reads) = try await withExpired()
        b.transport.failNext(.fetch, with: .timedOut)
        await schedule.appLaunched()
        _ = try await wait(schedule, b, for: 2, reads)
        let slow = b.transport.holdNext(.fetch)
        await schedule.macWoke()
        await slow.reached()
        await schedule.purgeDue()
        await slow.release()
        _ = try await wait(schedule, b, for: 3, reads)
        XCTAssertEqual(try b.credentials, recycled)

        let hold = b.transport.holdNext(.fetch)
        await schedule.macWoke()
        await hold.reached()
        // Both are restored: a purge that deletes one sends that at once, which reads once more.
        for name in ["first", "second"] { insert(try await a.item(Mac.id(name), [(a, 2)], "SYNTHETIC-\(name)", "synthetic-restored")) }
        let purges = [Task { await schedule.purgeDue() }, Task { await schedule.purgeDue() }]
        await arrive(schedule)
        await hold.release()
        for purge in purges { await purge.value }
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-first = synthetic-restored, ask", "SYNTHETIC-second = synthetic-restored, ask"])
        XCTAssertEqual(reads.given, [600, 600, 1_200, 600, 600].map { Duration.seconds($0) })
    }

    /// An applied fetch keeps some records staged by rule, and any of them may be a restoration: its credential stays, and
    /// the others are purged.
    func testACredentialWithAStagedRecordIsNotPurged() async throws {
        for isFrozen in [true, false] {
            try await startOver()
            let (a, b, schedule, _) = try await withExpired(), first = Mac.id("first")
            if isFrozen { insert(try await a.head(at: 1, digest: Mac.digest("other"))) } else { try b.fail(first) }
            insert(try await a.item(first, [(a, 2)], "SYNTHETIC-first", "synthetic-restored"))
            if !isFrozen { for _ in 0..<3 { try await b.coordinator.refresh() } }
            for _ in 0..<2 {
                await schedule.purgeDue()
                let isApplied = await b.coordinator.isApplied
                XCTAssertTrue(isApplied, "frozen: \(isFrozen)")
                XCTAssertEqual(try b.stagedItems, [SyncRecordName.item(first).text], "frozen: \(isFrozen)")
                XCTAssertEqual(try b.credentials, ["SYNTHETIC-first = synthetic-value, ask (deleted)"], "frozen: \(isFrozen)")
            }
            if isFrozen { insert(try await a.head()) } else { try b.repair(first) }
            await schedule.purgeDue()
            XCTAssertEqual(try b.stagedItems, [], "frozen: \(isFrozen)")
            XCTAssertEqual(try b.credentials, ["SYNTHETIC-first = synthetic-restored, ask"], "frozen: \(isFrozen)")
        }
    }

    /// Without an applied fetch, nothing is purged: it failed, or a record of it did, or the schedule has stopped.
    func testNothingIsPurgedWithoutAnAppliedFetch() async throws {
        let (a, b, schedule, reads) = try await withExpired(), bad = Mac.id("bad")
        await schedule.appLaunched()
        _ = try await wait(schedule, b, for: 2, reads)
        b.transport.failNext(.fetch, with: .other)
        await schedule.purgeDue()
        XCTAssertEqual(try b.credentials, recycled, "the fetch failed")
        try b.fail(bad)
        insert(try await a.item(bad, [(a, 1)], "SYNTHETIC-bad"))
        await schedule.purgeDue()
        XCTAssertEqual(try b.credentials, recycled, "a record failed")
        XCTAssertEqual(reads.count, 4)
        try b.repair(bad)
        await schedule.stop()
        XCTAssertEqual(try b.vault.purgeExpiredRecycledCredentials(), [])
        await schedule.purgeDue()
        XCTAssertEqual(try b.credentials, recycled, "stopped")
        XCTAssertEqual(reads.count, 4)

        try await b.relaunch()
        let another = SyncSchedule(b.coordinator, vault: b.vault, clock: b.clock)
        await another.purgeDue()
        XCTAssertEqual(try b.credentials, ["SYNTHETIC-bad = synthetic-value, ask"])
    }

    func testAStopDuringThePurgesFetchPurgesNothing() async throws {
        let (_, b, schedule, _) = try await withExpired(), hold = b.transport.holdNext(.fetch)
        let purge = Task { await schedule.purgeDue() }
        await hold.reached()
        await schedule.stop()
        await hold.release()
        await purge.value
        let isApplied = await b.coordinator.isApplied
        XCTAssertTrue(isApplied)
        XCTAssertEqual(try b.credentials, recycled)
    }

    // MARK: Stop

    /// Nothing is planned any more, neither by a trigger nor by the end of the fetch that ran, which no send joins either.
    func testAStoppedScheduleFetchesNothing() async throws {
        let (_, b, schedule, reads) = try await scheduled()
        let hold = b.transport.holdNext(.fetch)
        await schedule.appLaunched()
        await hold.reached()
        await schedule.stop()
        let send = Task { try await schedule.fetchBeforeSend() }
        await arrive(schedule)
        await hold.release()
        await assertThrows(SyncTransportError.cancelled) { try await send.value }
        await assertThrows(SyncTransportError.cancelled) { try await schedule.fetchBeforeSend() }
        await schedule.macWoke()
        await schedule.syncHintReceived()
        b.clock.advance(by: 600)
        for _ in 0..<20 { await Task.yield() }
        let next = await self.next(schedule, b)
        XCTAssertNil(next)
        XCTAssertEqual(reads.count, 1)
    }
}
