import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a joining Mac asks CloudKit for while it waits for its Add, and what ends that.
extension SyncEnrollmentJoinTests {
    // MARK: With and without an Add

    /// The founder uploads for the first time only after it has B's confirmation, so without a zone B waits, and asks for
    /// nothing but the tip.
    func testALibraryThatIsStillToBeFounded() async throws {
        try await beginWaiting(isFounded: false)
        try await pass(2 * Self.hour)
        try assertItWaits()
        XCTAssertEqual(scans, 0)
        let founding = SyncFounding(libraryID: Mac.libraryID, founder: a.mac.member, userRecordName: Mac.account), grant = try await a.mac.grant(founding.operation)
        try await a.sync.found(founding, allowRemote: true, approvedBy: grant)
        try await pass(5 * 60)
        try assertItWaits()
        XCTAssertEqual(scans, 1)
        try await add()
        try await pass(5 * 60)
        try assertItIsPlanned()
        XCTAssertEqual(scans, 2)
    }

    /// Only an answer that CloudKit gave after the deadline ends the wait. Afterwards B can join like any other Mac.
    func testAnAddThatNeverComes() async throws {
        for isFounded in [true, false] {
            for isCancelled in [false, true] {
                let name = "founded: \(isFounded), cancelled: \(isCancelled)"
                try await beginWaiting(isFounded: isFounded)
                if isCancelled {
                    try await cancel()
                    try await rest()
                }
                try await passToDeadline(-1)
                try assertItIs(isCancelled ? .cancelled : .waiting(since: try waitingSince()), nil, name)
                try await pass(5 * 60 + 1)
                try await assertItEnded(isCancelled ? nil : .notAdded, name)
                XCTAssertEqual(submissions.count, 1, name)
                XCTAssertEqual(b.log.count(.send), 0, name)
                try manage()
                try await pairAgain()
                try await confirm()
                try assertItWaits(nil, name)
            }
        }
    }

    /// There is no deadline for an Add that is there: whenever it is found, B goes on.
    func testAnAddAroundTheDeadline() async throws {
        for offset: TimeInterval in [-2 * Self.hour, -30 * 60, 60] {
            // Awake, B has had its answer by the deadline, and does not wait any more.
            for sleeps in [false, true] where sleeps || offset < 0 {
                try await beginWaiting()
                if sleeps, offset > 0 {
                    await quit()
                    advance(by: Self.day + Self.hour)
                } else { try await passToDeadline(offset) }
                if sleeps { await quit() }
                try await add()
                if sleeps {
                    advance(by: 3 * Self.day)
                    await b.launch()
                    try await rest()
                } else { try await pass(5 * 60) }
                try assertItIsPlanned(nil, "\(offset), \(sleeps)")
            }
        }
    }

    /// A scan that began before the deadline may have missed an Add that came in time, so it ends nothing.
    func testAScanAcrossTheDeadline() async throws {
        for comesLate in [true, false] {
            try await beginWaiting()
            try await passToDeadline(-61)
            advance(by: 60)
            let hold = b.hold(.scanZone)
            b.devices.screenDidUnlockOrWake()
            await hold.reached()
            if comesLate { try await add() }
            advance(by: 2)
            await hold.release()
            try await rest()
            try assertItWaits()
            try await pass(5 * 60)
            if comesLate { try assertItIsPlanned() } else { try await assertItEnded(.notAdded) }
        }
    }

    /// Without an answer nothing is known, however long that takes, and the state says why.
    func testWithoutAnAnswerNothingEnds() async throws {
        for call in [InMemorySyncTransport.Call.fetchRecords, .scanZone] {
            for error in [SyncTransportError.networkUnavailable, .timedOut, .accountUnavailable, .other] {
                let name = "\(call) \(error)"
                try await beginWaiting()
                try await passToDeadline(-1)
                try assertItWaits(nil, name)
                let count = scans + requests
                for _ in 0..<5 { b.mac.transport.failNext(call, with: error) }
                try await pass(5 * 60 + 1)
                try assertItWaits(.failed(error), name)
                try await pass(5 * 60)
                try assertItWaits(.failed(error), name)
                try await pass(Self.hour)
                try await assertItEnded(.notAdded, name)
                XCTAssertGreaterThanOrEqual(scans + requests, count + 6, name)
            }
        }
    }

    /// What only a newer version reads may be the Add, or what lies before it. So it is never "no Add", deadline or not.
    func testAnAddThatNeedsAnUpdate() async throws {
        for (below, sealed) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "below: \(below), sealed: \(sealed)"
            try await beginWaiting()
            let good = try await addWhatNeedsAnUpdate(below: below, sealed: sealed)
            try await pass(5 * 60)
            try assertItWaits(.needsUpdate, name)
            let count = scans
            try await pass(Self.hour - 1)
            XCTAssertEqual(scans, count, "it is as good as any other answer: \(name)")
            try await passToDeadline(3 * Self.day)
            try assertItWaits(.needsUpdate, "\(name), after the deadline")
            // As once the App has been updated.
            insert(good)
            try await relaunch()
            try assertItIsPlanned(nil, name)
        }
    }

    /// Anybody who writes to the account can put the tag on a record. One that B cannot open, or that another Mac than the
    /// one that B paired with signed, is no Add, and keeps nothing waiting.
    func testAnAddThatIsNone() async throws {
        for isForeign in [true, false] {
            try await beginWaiting()
            if isForeign {
                // A member that A has told `T`, say.
                let c = try await member("C"), joiner = enrolled!
                let own = SyncStatement.Member(card: joiner.joinerCard, headID: .random(), displayName: joiner.joinerName)
                let approval = try await c.grant(.add(own, enrollmentTag: joiner.enrollmentTag))
                _ = try await c.coordinator.append(approvedBy: approval) {
                    SyncChainDraft(body: .add(own, enrollmentTag: joiner.enrollmentTag, enrollerHeadCounter: 1),
                                   epochKeys: $0.keyring.epochKeys, transcript: joiner.transcript)
                }
            } else {
                let add = try await add()
                var record = try record(add.recordName)
                record.body = Data("synthetic".utf8)
                insert(record)
            }
            try await pass(5 * 60)
            try assertItWaits(nil, "foreign: \(isForeign)")
            try await passToDeadline(5 * 60)
            try await assertItEnded(.notAdded, "foreign: \(isForeign)")
        }
    }

    // MARK: After the Add

    /// The App stops after B has stored the chain with its Add, and before its state says so. That needs no network to go on.
    func testAStopBeforeTheStateSaysThatBWasAdded() async throws {
        try await beginWaiting()
        try await add()
        let enrolled = enrolled!
        let answer = try await b.sync.withCoordinator {
            try await $0.join(transcript: enrolled.transcript, addedBy: enrolled.memberCard)
        }
        XCTAssertEqual(answer, .joined)
        XCTAssertEqual(try stored?.isWaiting, true)
        await quit()
        b.prepare { $0.failNext(.fetchRecords, with: .networkUnavailable) }
        await b.launch()
        try await rest()
        try assertItIs(.reading, .failed(.networkUnavailable))
    }

    /// A Remove of B ends the join, before and after it was found, also one that comes with the Add.
    func testARemovalBeforeTheMerge() async throws {
        for (isFound, isCancelled) in [(false, false), (true, false), (true, true)] {
            let name = "found: \(isFound), cancelled: \(isCancelled)"
            try await beginWaiting()
            let add = try await add()
            if isFound {
                try await pass(5 * 60)
                try assertItIsPlanned(nil, name)
            }
            if isCancelled {
                // Its Leave does not get through before the Remove.
                b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
                try await cancel()
                try await rest()
                try assertItIs(.leaving, .failed(.networkUnavailable), name)
            }
            _ = try await a.sync.withCoordinator {
                try await $0.append { pass in
                    let epoch = pass.chain.state.newestEpoch + 1
                    return SyncChainDraft(
                        body: .remove(target: add.digest, exposure: .replacedOrReset, newEpoch: epoch, departed: [], recoveryKey: .keep),
                        epochKeys: pass.keyring.epochKeys.merging([epoch: .init(size: .bits256)]) { $1 })
                }
            }
            try await pass(5 * 60)
            try await assertItEnded(.removed, name)
            XCTAssertEqual(b.script.authenticationReasons.count, isCancelled ? 2 : 1)
            // Also right after a stop, B can join again.
            try await relaunch()
            try await assertItEnded(.removed, name)
            try manage()
            try await pairAgain()
            try await confirm()
            try await self.add()
            try await pass(5 * 60)
            try assertItIsPlanned(nil, name)
        }
    }

    /// The library has been deleted since it added B. That is for the person to decide on, and there is nothing to leave.
    func testALibraryThatIsGone() async throws {
        try await beginWaiting()
        try await add()
        try await pass(5 * 60)
        try assertItIsPlanned()
        server.deleteZone(Mac.libraryID)
        try await pass(5 * 60)
        try assertItIs(.reading, .libraryGone)
        b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await pass(5 * 60)
        try assertItIs(.reading, .failed(.networkUnavailable), "and its plan does not come back")
        try await relaunch()
        try await pass(Self.day)
        try assertItIs(.reading, .libraryGone)
        try await cancel()
        try await assertItEnded(nil)
        XCTAssertEqual(b.log.count(.send), 0)
    }

    /// The end may fail here too, and then it is tried again as rarely as anything else.
    func testAnEndThatCannotBeStored() async throws {
        for isLeaving in [false, true] {
            let name = "leaving: \(isLeaving)"
            try await beginWaiting(isFounded: isLeaving)
            if isLeaving {
                try await add()
                try await pass(5 * 60)
                b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
                try await cancel()
                try await rest()
                server.deleteZone(Mac.libraryID)
            } else { try await passToDeadline(-1) }
            try execute("CREATE TRIGGER synthetic BEFORE DELETE ON sync_state BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
            let count = requests
            try await pass(20 * 60)
            XCTAssertEqual(join.state?.obstacle, .failed(.other), name)
            XCTAssertTrue((2...8).contains(requests - count), "\(name): \(requests - count)")
            try execute("DROP TRIGGER synthetic")
            try await pass(Self.hour)
            try await assertItEnded(isLeaving ? nil : .notAdded, name)
        }
    }

    /// Nothing can be stored where the library could not be prepared for sync, so nothing waits, however long the App runs.
    func testALibraryWithoutSync() async throws {
        try await beginWaiting()
        await quit()
        let store = try b.mac.vault.store, schema = store.syncSchema
        store.syncSchema = .beforeSync
        await b.launch()
        try await until("the state says so") { self.b.state == .storageUnavailable }
        try await rest()
        XCTAssertNil(join.steps)
        XCTAssertNil(join.state)
        store.syncSchema = schema
        try await relaunch()
        try assertItWaits()
    }

    // MARK: What it costs

    /// A day of waiting: the tip every five minutes, and a scan every hour.
    func testADayOfWaiting() async throws {
        try await beginWaiting()
        XCTAssertEqual([scans, requests], [1, 1])
        try await pass(Self.day - Self.hour)
        XCTAssertEqual(scans, 24)
        XCTAssertEqual(requests, 1 + 23 * 12)
        XCTAssertEqual(b.log.count(.made), 1)
        XCTAssertEqual(b.log.count(.fetch) + b.log.count(.send) + b.log.count(.listZones), 0)
        try assertItWaits()
    }

    /// Besides, one after a launch, one after a wake, and one for every change of the tip.
    func testWhatIsAReasonToScan() async throws {
        try await beginWaiting()
        try await pass(10 * 60)
        XCTAssertEqual(scans, 1)
        try await rotate()
        XCTAssertEqual(scans, 1)
        try await pass(5 * 60)
        XCTAssertEqual(scans, 2, "the tip has changed")
        try await pass(5 * 60)
        XCTAssertEqual(scans, 2)
        b.devices.screenDidUnlockOrWake()
        try await rest()
        XCTAssertEqual(scans, 3, "the Mac has woken")
        // The screen is unlocked a moment later.
        advance(by: 10)
        b.devices.screenDidUnlockOrWake()
        try await rest()
        XCTAssertEqual(scans, 3)
        try await relaunch()
        XCTAssertEqual(scans, 4, "the App has started")
        // Opening the gate again is none.
        await b.devices.accountMayHaveChanged()
        try await rest()
        XCTAssertEqual(scans, 4)
        try await add()
        try await pass(5 * 60)
        try assertItIsPlanned()
        XCTAssertEqual(scans, 5)
        b.devices.screenDidUnlockOrWake()
        try await rest()
        try await pass(2 * Self.hour)
        XCTAssertEqual(scans, 5, "nothing is missing any more")
        try await relaunch()
        XCTAssertEqual(scans, 6)
    }

    /// The person watches, so B asks every ten seconds.
    func testAnOpenWindowAsksMoreOften() async throws {
        try await beginWaiting()
        let requests = requests
        join.isWatched = true
        try await rest()
        try await pass(60)
        XCTAssertEqual(self.requests, requests + 6)
        XCTAssertEqual(scans, 1)
        try await add()
        try await pass(10)
        try assertItIsPlanned()
        join.isWatched = false
        try await pass(10)
        let count = self.requests
        try await pass(5 * 60 - 20)
        XCTAssertEqual(self.requests, count)
    }

    /// CloudKit's own waits come first.
    func testItObeysAWait() async throws {
        try await beginWaiting()
        b.mac.transport.failNext(.fetchRecords, with: .rateLimited(retryAfter: 2 * Self.hour))
        try await pass(5 * 60)
        let count = scans + requests
        try assertItWaits(.failed(.rateLimited(retryAfter: 2 * Self.hour)))
        try await pass(2 * Self.hour - 1)
        XCTAssertEqual(scans + requests, count)
        try await pass(5 * 60)
        XCTAssertGreaterThan(scans + requests, count)
        try assertItWaits()
    }

    /// A scan that fails is tried again after a minute, then after twice as long each time, up to an hour. A tip that has
    /// changed, or that could not be asked for and now answers, is a new reason.
    func testAScanThatFails() async throws {
        try await beginWaiting()
        try await pass(Self.hour - 60)
        let clock = b.mac.clock, start = clock.now(), count = scans
        for _ in 0..<9 { b.mac.transport.failNext(.scanZone, with: .other) }
        var times: [Int] = []
        while times.count < 9, clock.now().timeIntervalSince(start) < Self.day {
            let before = scans
            try await pass(30)
            if scans > before { times.append(Int(clock.now().timeIntervalSince(start)) / 60) }
        }
        XCTAssertEqual(scans, count + 9)
        XCTAssertEqual(zip(times.dropFirst(), times).map(-), [1, 2, 4, 8, 16, 32, 60, 60])
        try assertItWaits(.failed(.other))
        // The connection goes, and comes back.
        b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await pass(5 * 60)
        try assertItWaits(.failed(.networkUnavailable))
        XCTAssertEqual(scans, count + 9)
        try await pass(5 * 60)
        XCTAssertEqual(scans, count + 10)
        try assertItWaits()
    }

    /// A clock that is set back only makes it wait longer.
    func testAClockThatIsSetBack() async throws {
        try await beginWaiting()
        try await passToDeadline(-1)
        advance(by: -Self.day)
        try await relaunch()
        try await pass(Self.day)
        try assertItWaits()
        try await pass(5 * 60 + 1)
        try await assertItEnded(.notAdded)
    }

    func waitingSince() throws -> Date {
        guard case .awaitingAdd(let waiting)? = try stored?.enrollment.state else { throw SyncEnrollmentChanged() }
        return waiting.since
    }
}
