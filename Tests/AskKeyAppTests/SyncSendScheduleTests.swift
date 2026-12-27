import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// When a cycle runs, and what holds it back (credential-sync spec → Sending → Schedule). Every wait is on the manual
/// clock. Synthetic values only.
final class SyncSendScheduleTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// A schedule that has started on `mac`, and that has nothing left to do for now.
    private func started(_ mac: Mac) async throws -> (schedule: SyncSchedule, log: SyncSendLog) {
        let log = try await mac.logged()
        let schedule = SyncSchedule(mac.coordinator, vault: mac.vault, clock: mac.clock)
        await schedule.appLaunched()
        try await rest(schedule)
        log.clear()
        return (schedule, log)
    }

    /// Returns once no fetch and no cycle runs, and the tasks that a change has started have reached the schedule. A fetch
    /// that is due by now and has not started is not over either.
    private func rest(_ schedule: SyncSchedule, line: UInt = #line) async throws {
        for _ in 0..<20 { await Task.yield() }
        try await until("it rests", line: line) {
            let (isFetching, cycle, next, now) = await (schedule.isFetching, schedule.cycle, schedule.next, schedule.clock.now())
            return !isFetching && cycle == nil && next.map { $0 > now } ?? false
        }
    }

    private func next(_ schedule: SyncSchedule, _ mac: Mac) async -> TimeInterval? {
        await schedule.next.map { $0.timeIntervalSince(mac.clock.now()) }
    }

    /// A cycle that has ended asks for the time of what it left only then, so it can come after `rest`.
    private func waits(_ seconds: TimeInterval, _ schedule: SyncSchedule, _ mac: Mac, line: UInt = #line) async throws {
        try await until("what is left waits \(seconds) s", line: line) { await next(schedule, mac) == seconds }
    }

    /// Moves the clock, and lets the schedule do what is due by then.
    private func pass(_ seconds: TimeInterval, _ schedule: SyncSchedule, _ mac: Mac, line: UInt = #line) async throws {
        mac.clock.advance(by: seconds)
        try await rest(schedule, line: line)
    }

    // MARK: What starts a cycle

    /// Whatever the person changes or decides goes at once, without a trigger and without a wait.
    func testAChangeAndADecisionGoAtOnce() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1]
        try a.create("SYNTHETIC-ONE")
        try await assertSame(macs)
        let (schedule, log) = try await started(a), id = try a.item("SYNTHETIC-ONE")
        let steps: [(what: String, change: () throws -> Void)] = [
            ("create", { try a.create("SYNTHETIC-TWO") }), ("edit", { try a.change("SYNTHETIC-TWO", to: "synthetic-second") }),
            ("hide", { try a.set("SYNTHETIC-TWO", .hidden) }), ("recycle", { try a.recycle("SYNTHETIC-TWO") }),
            ("restore", { try a.restore("SYNTHETIC-TWO") }), ("delete", { try a.delete("SYNTHETIC-TWO") }),
            ("group", { try a.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .accepted) })
        ]
        for step in steps {
            log.clear()
            try step.change()
            try await until(step.what) { try a.isIdle }
            XCTAssertFalse(log.items.isEmpty, step.what)
            try await rest(schedule)
        }

        // A decision, over a conflict that both know.
        try b.change("SYNTHETIC-ONE", to: "synthetic-b")
        try await b.sync()
        try a.change("SYNTHETIC-ONE", to: "synthetic-a")
        try await until("the conflict is here") { try !a.vault.syncConflicts().isEmpty }
        try await rest(schedule)
        log.clear()
        try a.decide(.keepThisMacs)
        try await until("the resolution is sent") { log.items.contains { $0.contains(.item(id)) } }
        try await rest(schedule)

        // Ignore, for a change that waits for it.
        var strange = try record(.item(id))
        strange.body = Data(count: 64)
        insert(strange)
        try a.change("SYNTHETIC-ONE", to: "synthetic-last")
        try await rest(schedule)
        XCTAssertFalse(try a.isIdle)
        _ = try a.vault.ignoreSyncSetAsideRecords(using: .accepted)
        try await until("the change is sent") { try a.isIdle }
        await schedule.stop()
        try await assertSame(macs)
    }

    /// Who asks for a fetch before something of its own, such as a purge, hears of a wait at once and leaves nothing behind.
    func testAFetchBeforeSomethingElseSaysTheWait() async throws {
        let a = try await library("A", "B")[0], (schedule, log) = try await started(a)
        await a.coordinator.wait.note(SyncTransportError.networkUnavailable, at: a.clock.now())
        await assertThrows(SyncTransportError.networkUnavailable) { try await schedule.fetchBeforeSend() }
        let next = await next(schedule, a)
        XCTAssertEqual(next, 300)
        XCTAssertEqual(log.fetchCount, 0)
        await schedule.stop()
    }

    /// The head that an Add names goes by itself: at once, or after the scheduled fetch that lets go what comes before it.
    func testAnAddSendsTheHeadAfterTheUploads() async throws {
        for waits in [false, true] {
            try await startOver()
            let a = try await library("A", "B")[0], c = try mac("C"), (schedule, log) = try await started(a)
            if waits {
                a.transport.failNext(.send, with: .other)
                try a.create("SYNTHETIC-ONE")
                try await until("it has no answer") { log.items.count == 1 }
                try await rest(schedule)
            }
            let last = try XCTUnwrap(a.keptHead(a.admission)).counter, consent = try await a.consent(toAdd: c)
            _ = try await a.coordinator.append(approvedBy: consent) { [member = c.member] pass in
                SyncChainDraft(body: .add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: Mac.transcript("C")),
                                          enrollerHeadCounter: last + 1),
                               epochKeys: pass.keyring.epochKeys, transcript: Mac.transcript("C"))
            }
            if waits {
                try await rest(schedule)
                XCTAssertEqual(log.headCount, 0)
                a.clock.advance(by: 300)
            }
            try await until("the head is there") { (try a.keptHead(a.admission)?.counter ?? 0) > last }
            XCTAssertEqual(log.headCount, 1)
            XCTAssertEqual(log.items.count, waits ? 2 : 0)
            XCTAssertEqual(try a.keptHead(a.admission)?.versions.count, waits ? 1 : 0)
            await schedule.stop()
        }
    }

    /// Changes that come together share one fetch and one batch.
    func testChangesThatComeTogetherGoTogether() async throws {
        let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
        let hold = a.transport.holdNext(.fetch)
        try a.create("SYNTHETIC-1")
        await hold.reached()
        for index in 2...5 { try a.create("SYNTHETIC-\(index)") }
        for _ in 0..<20 { await Task.yield() }
        await hold.release()
        try await until("all are sent") { try a.isIdle }
        try await rest(schedule)
        XCTAssertEqual(log.items.map(\.count), [5])
        XCTAssertEqual(log.fetchCount, 1)
        await schedule.stop()
    }

    /// A change that comes after the last turn of a cycle has read the queue, and before the cycle has ended, goes at once
    /// too, and takes no other fetch.
    func testAChangeDuringTheLastTurnIsNotMissed() async throws {
        let a = try await library("A", "B")[0], id = try a.create("SYNTHETIC-START")
        let (schedule, log) = try await started(a), once = Once()
        // The last turn asks for the time once it has found the queue empty and a head that is not due yet.
        a.clock.onNow { [vault = a.vault] in
            guard log.items.count == 1, (try? vault.syncBuiltVersions().isEmpty) == true, once.take() else { return }
            try? vault.createCredentialGroup("SYNTHETIC-GROUP", using: .accepted)
            let heard = DispatchSemaphore(value: 0)
            Task.detached {
                let end = ContinuousClock.now + .seconds(10)
                while await !schedule.hasChange, ContinuousClock.now < end { await Task.yield() }
                heard.signal()
            }
            _ = heard.wait(timeout: .now() + 10)
        }
        try a.change("SYNTHETIC-START", to: "synthetic-second")
        try await until("both are sent") { log.items.count == 2 }
        a.clock.onNow(nil)
        try await rest(schedule)
        XCTAssertEqual(log.items.map(\.count), [1, 1])
        XCTAssertEqual(log.items.first, [.item(id)])
        XCTAssertEqual(log.fetchCount, 1)
        XCTAssertTrue(try a.isIdle)
        await schedule.stop()
    }

    /// Nothing that a cycle does starts another one.
    func testACycleEndsWithItself() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], (schedule, log) = try await started(a)
        try b.create("SYNTHETIC-B")
        try await b.sync()
        try a.create("SYNTHETIC-A")
        try await until("it is sent") { try a.isIdle }
        try await rest(schedule)
        let batches = log.batches.count
        // Only the head is left, for the minute after the last one.
        try await waits(60, schedule, a)
        try await pass(60, schedule, a)
        XCTAssertEqual(log.batches.count, batches + 1)
        XCTAssertEqual(log.headCount, 1)
        for _ in 0..<3 {
            let next = await next(schedule, a)
            XCTAssertEqual(next, 300)
            try await pass(300, schedule, a)
        }
        XCTAssertEqual(log.batches.count, batches + 1)
        await schedule.stop()
    }

    // MARK: What comes between two batches

    /// A change and an append that come while a body goes up are next, before the body that waits.
    func testWhatComesDuringABatchGoesBeforeTheNext() async throws {
        let macs = try await library("A", "B"), a = macs[0]
        for name in ["first", "second"] { try a.create("SYNTHETIC-\(name)") }
        try await assertSame(macs)
        let (schedule, log) = try await started(a), large = large()
        let holdFetch = a.transport.holdNext(.fetch)
        try a.change("SYNTHETIC-first", to: large)
        try a.change("SYNTHETIC-second", to: large + large)
        await holdFetch.reached()
        let hold = a.transport.holdNext(.send, at: .request)
        await holdFetch.release()
        await hold.reached()
        let coordinator = a.coordinator!, append = Task { try await a.rotate() }
        try await until("the append waits") { await !coordinator.waiting.isEmpty }
        // The Hide ends the upload at once, so what is to go with it is there before.
        let small = try a.create("SYNTHETIC-SMALL")
        try a.set("SYNTHETIC-second", .hidden)
        await hold.release()
        let statement = try await append.value
        try await until("all is sent") { try a.isIdle }
        try await rest(schedule)
        let names = log.batches.map { $0.saves.map(\.name) }.filter { $0 != [.head(a.member.headID)] }
        XCTAssertEqual(names.first, [try .item(a.item("SYNTHETIC-first"))])
        XCTAssertEqual(names[1].count { $0.recordType == .member }, 2, "the statement \(statement.recordName)")
        XCTAssertTrue(names[2].contains(.item(small)))
        // A Rotate came between, so the second body goes under the new epoch.
        XCTAssertEqual(log.batches.last { $0.saves.contains { $0.name.recordType == .item } }?.saves.first?.epoch, 2)
        await schedule.stop()
        try await assertSame(macs)
    }

    /// A Hide does not wait for the upload of another credential, nor for a fetch that was given longer because the
    /// connection is slow. Recording it is all that takes.
    func testAHideWaitsForNothingThatTakesLong() async throws {
        for isFetch in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], b = macs[1]
            try a.create("SYNTHETIC-ONE", permission: .allowed)
            try await assertSame(macs)
            let (schedule, log) = try await started(a), one = try name(a, "SYNTHETIC-ONE")
            if isFetch {
                a.transport.failNext(.fetch, with: .timedOut)
                try await pass(300, schedule, a)
            }
            let hold = a.transport.holdNext(isFetch ? .fetch : .send)
            if isFetch { a.clock.advance(by: 300) } else { try a.create("SYNTHETIC-TWO", large()) }
            await hold.reached()
            log.clear()
            try a.set("SYNTHETIC-ONE", .hidden)
            await hold.cancelled()
            try await until("the Hide is sent") { log.items.contains([one]) }
            try await rest(schedule)
            XCTAssertEqual(log.items, isFetch ? [[one]] : [[one], [try name(a, "SYNTHETIC-TWO")]])
            await schedule.stop()
            try await b.coordinator.refresh()
            XCTAssertTrue(try b.shown.contains("SYNTHETIC-ONE = synthetic-value, hidden"))
            try await assertSame(macs)
        }
    }

    // MARK: Waits

    /// A wait that a send meets holds the schedule's fetch and an append back, and what it left goes at its end.
    func testAWaitOfASendHoldsTheOthersBack() async throws {
        let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
        a.transport.failNext(.send, with: .rateLimited(retryAfter: 120))
        try a.create("SYNTHETIC-ONE")
        try await until("the send was refused") { !log.items.isEmpty }
        try await rest(schedule)
        try await waits(120, schedule, a)
        log.clear()
        try a.create("SYNTHETIC-TWO")
        await schedule.macWoke()
        await schedule.syncHintReceived()
        try await rest(schedule)
        let next = await next(schedule, a)
        XCTAssertEqual(next, 120)
        await assertThrows(SyncTransportError.rateLimited(retryAfter: 120)) { try await a.rotate() }
        await assertThrows(SyncTransportError.rateLimited(retryAfter: 120)) { try await schedule.fetchBeforeSend() }
        XCTAssertEqual(log.batches, [])
        XCTAssertNil(try a.stored)
        a.clock.advance(by: 119)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(log.batches, [])
        try await pass(1, schedule, a)
        try await until("both are sent") { try a.isIdle }
        try await rest(schedule)
        await schedule.stop()
        try await assertSame(macs)
    }

    /// A wait that an append or its read by name meets holds the schedule back.
    func testAWaitOfAnAppendHoldsTheScheduleBack() async throws {
        for call in [InMemorySyncTransport.Call.send, .fetchRecords] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
            a.transport.failNext(call, with: .rateLimited(retryAfter: 600))
            await assertThrows(SyncTransportError.rateLimited(retryAfter: 600)) { try await a.rotate() }
            log.clear()
            try a.create("SYNTHETIC-ONE")
            try await rest(schedule)
            await schedule.macWoke()
            let next = await next(schedule, a)
            XCTAssertEqual(next, 600, "\(call)")
            XCTAssertEqual(log.batches, [], "\(call)")
            try await pass(600, schedule, a)
            try await until("it is sent") { try a.isIdle }
            try await rest(schedule)
            await schedule.stop()
        }
    }

    /// The network is not there when the change is made, once or for longer. It goes at the end of the first wait after which
    /// the network is there, without another trigger, and not with the next scheduled fetch. After any other failure it goes
    /// with that one.
    func testAChangeWithoutTheNetworkGoesOnceItsWaitIsOver() async throws {
        for (errors, wait) in [([.networkUnavailable], 30), ([.networkUnavailable, .networkUnavailable], 30),
                               ([.networkUnavailable, .networkUnavailable, .networkUnavailable], 30), ([.other], 300), ([.timedOut], 300)]
            as [([SyncTransportError], TimeInterval)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a), what = "\(errors)"
            for error in errors { a.transport.failNext(.fetch, with: error) }
            try a.create("SYNTHETIC-ONE")
            for count in 1...errors.count {
                try await until("fetch \(count) failed") { log.fetchCount == count }
                try await rest(schedule)
                let next = await next(schedule, a), failure = try await a.status.fetchFailure
                XCTAssertEqual(failure, errors[count - 1], what)
                XCTAssertEqual(next, wait, what)
                XCTAssertEqual(log.batches, [], what)
                try await pass(wait, schedule, a)
            }
            try await until("it is sent") { try a.isIdle }
            XCTAssertEqual(log.fetchCount, errors.count + 1, what)
            await schedule.stop()
            try await rest(stopped: schedule)
        }
    }

    /// A send may take 600 seconds, and a scheduled fetch comes after 300, so one is waiting when a send times out. It does
    /// not let the version go again that has just timed out: what is after it in the queue goes, the head too. The version
    /// goes once more after the next scheduled fetch, or after an hour if it is an upload.
    func testASendThatTimesOutLetsTheOthersGo() async throws {
        // A restriction in an asset before an edit, and two versions that take a batch each.
        for (name, first, second) in [("a restriction", 1_000_000, 10), ("a batch", 300_000, 350_000)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0]
            try a.create("SYNTHETIC-1", String(repeating: "1", count: first), permission: .allowed)
            try a.create("SYNTHETIC-2", String(repeating: "2", count: 10))
            try await assertSame(macs)
            let (schedule, log) = try await started(a), items = try [1, 2].map { try a.item("SYNTHETIC-\($0)") }.map(SyncRecordName.item)
            let coordinator = a.coordinator!, fetching = a.transport.holdNext(.fetch)
            if name == "a restriction" { try a.set("SYNTHETIC-1", .hidden) } else { try a.change("SYNTHETIC-1", to: String(repeating: "3", count: first)) }
            try a.change("SYNTHETIC-2", to: String(repeating: "4", count: second))
            await fetching.reached()
            let sending = a.transport.holdNext(.send, at: .request)
            await fetching.release()
            await sending.reached()
            let sent = Set(log.items[0])
            XCTAssertEqual(sent.count, 1, name)
            a.clock.advance(by: 300)
            try await until("the scheduled fetch waits") { await !coordinator.waiting.isEmpty }
            let next = a.transport.holdNext(.send)
            a.clock.advance(by: 300)
            a.awake.advance(by: SyncTransportDeadline.standard)
            await next.reached()
            XCTAssertEqual(log.items.map(Set.init), [sent, Set(items).subtracting(sent)], name)
            await next.release()
            try await until("the head is there") { log.headCount == 1 }
            try await rest(schedule)
            XCTAssertEqual(log.items.count, 2, name)
            let status = try await a.status
            XCTAssertEqual(status.notSynced.map(\.value), [.timedOut], name)
            try await pass(300, schedule, a)
            if name == "a restriction" {
                XCTAssertEqual(log.items.count, 2)
                try await pass(3_300, schedule, a)
            }
            try await until("it goes again") { try a.isIdle }
            XCTAssertEqual(log.items.map(Set.init).last, sent, name)
            await schedule.stop()
            try await rest(stopped: schedule)
            try await assertSame(macs)
        }
    }

    /// The fetch that a cycle asks for, here for the head's minute, is no scheduled one: what rests goes on resting.
    func testTheCyclesOwnFetchIsNoScheduledOne() async throws {
        let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
        // CloudKit saved one of the two and told of it.
        a.transport.failNext(.send, with: .other, after: 1, reporting: 1)
        // Both are there before the cycle that sends them.
        let fetch = a.transport.holdNext(.fetch)
        for name in ["SYNTHETIC-1", "SYNTHETIC-2"] { try a.create(name) }
        try await until("the fetch has started") { log.fetchCount == 1 }
        await fetch.release()
        try await until("they are sent") { log.items.count == 1 }
        try await rest(schedule)
        try await waits(60, schedule, a)
        try await pass(60, schedule, a)
        XCTAssertEqual(log.headCount, 1)
        XCTAssertEqual(log.items.count, 1)
        let next = await next(schedule, a)
        XCTAssertEqual(next, 300)
        try await pass(300, schedule, a)
        try await until("the other goes again") { try a.isIdle }
        XCTAssertEqual(log.items.map(\.count), [2, 1])
        await schedule.stop()
        try await rest(stopped: schedule)
        try await assertSame(macs)
    }

    /// A fetch that a wait holds back, or that brings one, comes again at its end, and is of the same kind then: one for a
    /// change lets nothing go that rests, and a scheduled one does.
    func testAFetchThatComesAgainIsOfTheSameKind() async throws {
        for isScheduled in [false, true] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a), coordinator = a.coordinator!
            a.transport.failNext(.send, with: .other)
            let first = SyncRecordName.item(try a.create("SYNTHETIC-1"))
            try await until("it is sent") { log.items.count == 1 }
            try await rest(schedule)
            if isScheduled {
                // The wait comes while the fetch waits for its turn.
                a.transport.failNext(.send, with: .networkUnavailable, after: 1)
                let hold = a.transport.holdNext(.send)
                try a.create("SYNTHETIC-2")
                await hold.reached()
                await schedule.macWoke()
                try await until("the fetch waits") { await !coordinator.waiting.isEmpty }
                await hold.release()
            } else {
                let count = log.fetchCount
                a.transport.failNext(.fetch, with: .networkUnavailable)
                try a.create("SYNTHETIC-2")
                try await until("the fetch fails") { log.fetchCount == count + 1 }
            }
            try await rest(schedule)
            let next = await next(schedule, a)
            XCTAssertEqual(next, 30)
            try await pass(30, schedule, a)
            XCTAssertEqual(log.items.flatMap { $0 }.count { $0 == first }, isScheduled ? 2 : 1, "scheduled: \(isScheduled)")
            await schedule.stop()
            try await rest(stopped: schedule)
            try await assertSame(macs)
        }
    }

    private func rest(stopped schedule: SyncSchedule) async throws {
        try await until("its cycle ends") {
            let (isFetching, cycle) = await (schedule.isFetching, schedule.cycle)
            return !isFetching && cycle == nil
        }
    }

    // MARK: Stop

    /// A schedule that stops lets the batch end that is on its way, and nothing after it.
    func testAStoppedScheduleSendsNothingMore() async throws {
        let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
        let large = String(repeating: "l", count: 1_000_000), hold = a.transport.holdNext(.send)
        try a.create("SYNTHETIC-1", large)
        await hold.reached()
        try a.create("SYNTHETIC-2", large)
        await schedule.stop()
        await hold.release()
        try await rest(stopped: schedule)
        log.clear()
        try a.create("SYNTHETIC-3")
        a.clock.advance(by: 600)
        for _ in 0..<20 { await Task.yield() }
        try await rest(stopped: schedule)
        XCTAssertEqual(log.items, [])
        XCTAssertEqual(log.fetchCount, 0)
        let next = await next(schedule, a)
        XCTAssertNil(next)
        try await assertSame(macs)
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var isTaken = false

    /// True for the first caller alone.
    func take() -> Bool {
        lock.withLock {
            defer { isTaken = true }
            return !isTaken
        }
    }
}
