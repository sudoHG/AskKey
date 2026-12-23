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

    /// Lets the others run until `condition` holds, and ends the test when it still does not after twenty seconds.
    private func until(_ what: String, line: UInt = #line, _ condition: () async throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while try await !condition() {
            guard ContinuousClock.now < end else {
                XCTFail("still waiting until \(what)", line: line)
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    /// Returns once no fetch and no cycle runs, and the tasks that a change has started have reached the schedule.
    private func rest(_ schedule: SyncSchedule, line: UInt = #line) async throws {
        for _ in 0..<20 { await Task.yield() }
        try await until("it rests", line: line) {
            let (isFetching, cycle, next) = await (schedule.isFetching, schedule.cycle, schedule.next)
            return !isFetching && cycle == nil && next != nil
        }
    }

    private func next(_ schedule: SyncSchedule, _ mac: Mac) async -> TimeInterval? {
        await schedule.next.map { $0.timeIntervalSince(mac.clock.now()) }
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
            ("group", { try a.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow) })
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
        _ = try a.vault.ignoreSyncSetAsideRecords(using: .allow)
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

    /// The head that an Add waits for goes at once too.
    func testAnAddSendsTheHead() async throws {
        let a = try await library("A", "B")[0], c = try mac("C"), (schedule, log) = try await started(a)
        let last = try XCTUnwrap(a.keptHead(a.admission)).counter, consent = try await a.consent(toAdd: c)
        _ = try await a.coordinator.append(approvedBy: consent) { [member = c.member] pass in
            SyncChainDraft(body: .add(member, enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: Mac.transcript("C")),
                                      enrollerHeadCounter: last + 1),
                           epochKeys: pass.keyring.epochKeys, transcript: Mac.transcript("C"))
        }
        try await until("the head is there") { (try a.keptHead(a.admission)?.counter ?? 0) > last }
        XCTAssertEqual(log.headCount, 1)
        await schedule.stop()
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
            try? vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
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
        var next = await next(schedule, a)
        XCTAssertEqual(next, 60)
        try await pass(60, schedule, a)
        XCTAssertEqual(log.batches.count, batches + 1)
        XCTAssertEqual(log.headCount, 1)
        for _ in 0..<3 {
            next = await self.next(schedule, a)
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
        let (schedule, log) = try await started(a), large = String(repeating: "l", count: 1_000_000)
        let holdFetch = a.transport.holdNext(.fetch)
        try a.change("SYNTHETIC-first", to: large)
        try a.change("SYNTHETIC-second", to: large + large)
        await holdFetch.reached()
        let hold = a.transport.holdNext(.send, at: .request)
        await holdFetch.release()
        await hold.reached()
        let coordinator = a.coordinator!, append = Task { try await a.rotate() }
        try await until("the append waits") { await !coordinator.waiting.isEmpty }
        try a.set("SYNTHETIC-second", .hidden)
        let small = try a.create("SYNTHETIC-SMALL")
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

    // MARK: Waits

    /// A wait that a send meets holds the schedule's fetch and an append back, and what it left goes at its end.
    func testAWaitOfASendHoldsTheOthersBack() async throws {
        let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
        a.transport.failNext(.send, with: .rateLimited(retryAfter: 120))
        try a.create("SYNTHETIC-ONE")
        try await until("the send was refused") { !log.items.isEmpty }
        try await rest(schedule)
        var next = await next(schedule, a)
        XCTAssertEqual(next, 120)
        log.clear()
        try a.create("SYNTHETIC-TWO")
        await schedule.macWoke()
        await schedule.syncHintReceived()
        try await rest(schedule)
        next = await self.next(schedule, a)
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

    /// The network is not there when the change is made. It goes once the short wait is over, not with the next scheduled
    /// fetch. After another failure it goes with that one.
    func testAChangeWithoutTheNetworkGoesOnceItsWaitIsOver() async throws {
        for (error, wait) in [(SyncTransportError.networkUnavailable, 30), (.other, 300)] as [(SyncTransportError, TimeInterval)] {
            try await startOver()
            let macs = try await library("A", "B"), a = macs[0], (schedule, log) = try await started(a)
            a.transport.failNext(.fetch, with: error)
            try a.create("SYNTHETIC-ONE")
            try await until("the fetch failed") { try await a.status.fetchFailure == error }
            try await rest(schedule)
            let next = await next(schedule, a)
            XCTAssertEqual(next, wait, "\(error)")
            XCTAssertEqual(log.batches, [], "\(error)")
            try await pass(wait, schedule, a)
            try await until("it is sent") { try a.isIdle }
            await schedule.stop()
            try await rest(stopped: schedule)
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
