import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A join that the person cancels once this Mac has confirmed. Nothing takes the confirmation back, so this Mac leaves as
/// soon as it finds that it was added.
extension SyncEnrollmentJoinTests {
    private static let reasons = ["join a synced library", "cancel joining a synced library"]

    /// B has left: A's list does not have it, and the one Leave says why. The Leave names no head, because B has none.
    private func assertItLeft(_ add: SyncStatement, _ message: String = "", line: UInt = #line) async throws {
        try await assertItEnded(.left, message, line: line)
        let isListed = try await isListed(add)
        XCTAssertFalse(isListed, message, line: line)
        let leaves = try await a.sync.withCoordinator { await $0.pass?.chain.path.filter { $0.kind == .leave } }
        XCTAssertEqual(leaves?.map(\.body), [.leave(.joinCancelled, finalHead: nil)], message, line: line)
        XCTAssertEqual(b.script.authenticationReasons.filter { $0 == Self.reasons[1] }.count, 1, message, line: line)
    }

    /// It takes the management session and an authentication of its own. Without them nothing changes.
    func testCancelAsks() async throws {
        for isFound in [false, true] {
            try await beginWaiting()
            if isFound { try await add() }
            try await pass(5 * 60)
            let state = join.state
            b.script.managementActive = false
            await assertThrows(VaultError.managementAuthenticationRequired) { try await self.join.cancel() }
            b.script.managementActive = true
            b.script.authenticationResults = [.cancelled]
            await assertThrows(DeviceIdentityError.authenticationCancelled) { try await self.join.cancel() }
            try await rest()
            XCTAssertEqual(join.state, state)
            XCTAssertNil(try stored?.consentEnds)
            try await join.cancel()
            XCTAssertEqual(b.script.authenticationReasons, [Self.reasons[0], Self.reasons[1], Self.reasons[1]])
            XCTAssertEqual(try stored?.consentEnds, b.mac.clock.now().addingTimeInterval(Self.day))
        }
    }

    /// From the consent on, the confirmation is not sent any more, not even one that was on its way.
    func testNoConfirmationGoesAfterACancel() async throws {
        for isOnItsWay in [false, true] {
            try await beginPairing()
            let gate = AsyncStream<Void>.makeStream(), arrival = AsyncStream<Void>.makeStream()
            if isOnItsWay {
                inbox.beforeSubmission = { envelope in
                    guard envelope.kind == Int64(MessageKind.pairingConfirmation.rawValue) else { return }
                    arrival.continuation.finish()
                    for await _ in gate.stream {}
                }
            }
            try await confirm(failing: isOnItsWay ? [] : [.networkUnavailable], rests: !isOnItsWay)
            if isOnItsWay { for await _ in arrival.stream {} }
            let count = submissions.count
            try await join.cancel()
            gate.continuation.finish()
            try await rest()
            try assertItIs(.cancelled)
            try await pass(Self.hour)
            try await relaunch()
            try await pass(Self.hour)
            XCTAssertEqual(submissions.count, count)
            XCTAssertEqual(inbox.records(in: a.mac.card.deviceID).filter { $0.kind == Int64(MessageKind.pairingConfirmation.rawValue) }, [])
            try assertItIs(.cancelled)
            try await passToDeadline(5 * 60)
            try await assertItEnded(nil)
        }
    }

    /// The Add comes afterwards: B leaves without another question, with management locked and after a relaunch too.
    func testAnAddAfterACancel() async throws {
        for relaunches in [false, true] {
            try await beginWaiting()
            try await cancel()
            try await rest()
            try assertItIs(.cancelled)
            try await pass(Self.hour)
            try assertItIs(.cancelled)
            await quit()
            if !relaunches { await b.launch() }
            let add = try await add()
            if relaunches { await b.launch() }
            try await rest()
            try await pass(5 * 60)
            try await assertItLeft(add, "relaunched: \(relaunches)")
        }
    }

    /// The Add is there already, whether or not B has found it, and wherever the App stopped then.
    func testACancelOfAnAddThatIsThere() async throws {
        for steps in 0..<3 {
            for relaunches in [false, true] {
                let name = "\(steps), relaunched: \(relaunches)"
                try await beginWaiting()
                let add = try await add()
                if steps == 1 {
                    // The chain is stored, and the App stops before the state says so.
                    let enrolled = enrolled!
                    let answer = try await b.sync.withCoordinator {
                        try await $0.join(transcript: enrolled.transcript, addedBy: enrolled.memberCard)
                    }
                    XCTAssertEqual(answer, .joined)
                    XCTAssertEqual(try stored?.isWaiting, true, name)
                } else if steps == 2 {
                    try await pass(5 * 60)
                    try assertItIs(.found, nil, name)
                }
                if relaunches { try await relaunch() }
                try await cancel()
                try await pass(5 * 60)
                try await assertItLeft(add, name)
            }
        }
    }

    /// The prompt may be open for long. What the person cancels then is what there is after it.
    func testAnAddThatIsFoundUnderThePrompt() async throws {
        try await beginWaiting()
        var found: SyncStatement?
        b.script.duringAuthentication = {
            found = try? await self.add()
            try? await self.pass(5 * 60)
            XCTAssertEqual(self.join.state?.step, .found)
        }
        try await join.cancel()
        try await rest()
        try await assertItLeft(try XCTUnwrap(found))
    }

    /// The deadline passes under the prompt, and nothing is left to cancel.
    func testAWaitThatEndsUnderThePrompt() async throws {
        try await beginWaiting()
        b.script.duringAuthentication = { try? await self.passToDeadline(5 * 60) }
        try await join.cancel()
        try await assertItEnded(.notAdded)
    }

    /// A scan that finds the Add while the person cancels never makes B wait for a merge.
    func testAnAddThatARunningScanFinds() async throws {
        try await beginWaiting()
        let add = try await add(), hold = b.hold(.scanZone)
        advance(by: 5 * 60)
        await hold.reached()
        try await join.cancel()
        XCTAssertEqual(try stored?.isAdded, false)
        await hold.release()
        try await rest()
        try await assertItLeft(add)
    }

    /// A scan that has failed waits for its next time. The Leave does not wait for that.
    func testACancelAfterAScanThatFailed() async throws {
        try await beginWaiting()
        let add = try await add()
        try await pass(5 * 60)
        try await rotate()
        for _ in 0..<3 { b.mac.transport.failNext(.scanZone, with: .other) }
        try await pass(8 * 60)
        try assertItIs(.found, .failed(.other))
        try await cancel()
        try await rest()
        try await assertItLeft(add)
    }

    /// B has read a statement that does not open, and keeps not even its name.
    func testWhatWasSetAsideGoesToo() async throws {
        try await beginWaiting()
        let add = try await add(), name = SyncRecordName.statement(try XCTUnwrap(SyncDigest(rawValue: Data(repeating: 9, count: 32))))
        insert(SyncFetchedRecord(type: .member, name: name.text, formatVersion: 1, epoch: 0, body: Data("synthetic".utf8), systemFields: Data()))
        try await pass(5 * 60)
        try assertItIs(.found)
        XCTAssertEqual(try b.mac.vault.syncSetAsideRecords().map(\.recordName), [name.text])
        try await cancel()
        try await rest()
        try await assertItLeft(add)
    }

    // MARK: A Leave that does not get through

    /// It is tried again after a minute, then after twice as long each time, up to an hour. A wake and another tip are
    /// reasons of their own, and until then the state says why.
    func testALeaveThatFails() async throws {
        try await beginWaiting()
        let add = try await add()
        try await pass(5 * 60)
        for _ in 0..<30 { b.mac.transport.failNext(.send, with: .other) }
        let clock = b.mac.clock, start = clock.now()
        try await cancel()
        try await rest()
        try assertItIs(.leaving, .failed(.other))
        XCTAssertNotNil(try b.mac.stored)
        var times = [0]
        while times.count < 9, clock.now().timeIntervalSince(start) < Self.day {
            let before = b.log.count(.send)
            try await pass(30)
            if b.log.count(.send) > before { times.append(Int(clock.now().timeIntervalSince(start)) / 60) }
        }
        XCTAssertEqual(zip(times.dropFirst(), times).map(-), [1, 2, 4, 8, 16, 32, 60, 60])
        let sends = b.log.count(.send)
        b.devices.screenDidUnlockOrWake()
        try await rest()
        XCTAssertEqual(b.log.count(.send), sends + 1, "a wake")
        try await pass(30)
        try await rotate()
        // Asks at the next time, five minutes at most.
        try await pass(5 * 60)
        XCTAssertGreaterThan(b.log.count(.send), sends + 1, "another tip")
        try assertItIs(.leaving, .failed(.other))
        try await relaunch()
        try await assertItLeft(add)
    }

    /// Without a connection the Leave waits, but not for longer than the consent. Then the library that has added B waits
    /// for the merge again, and nothing is signed or sent until the person decides anew.
    func testAConsentThatIsOver() async throws {
        for isStored in [false, true] {
            try await beginWaiting()
            let add = try await add()
            try await pass(5 * 60)
            b.mac.transport.failNext(isStored ? .send : .fetchRecords, with: .networkUnavailable)
            try await cancel()
            try await rest()
            try assertItIs(.leaving, .failed(.networkUnavailable))
            XCTAssertEqual(try b.mac.stored != nil, isStored)
            await quit()
            advance(by: Self.day)
            let sends = b.log.count(.send)
            await b.launch()
            try await rest()
            try assertItIs(.found, nil, "stored: \(isStored)")
            XCTAssertNil(try b.mac.stored)
            try await rotate()
            try await pass(Self.day)
            try await relaunch()
            try assertItIs(.found)
            XCTAssertEqual(b.log.count(.send), sends)
            var isListed = try await isListed(add)
            XCTAssertTrue(isListed)
            XCTAssertEqual(b.script.authenticationReasons, Self.reasons)
            // The person may still choose either.
            try await cancel()
            try await assertItEnded(.left)
            isListed = try await self.isListed(add)
            XCTAssertFalse(isListed)
            XCTAssertEqual(b.script.authenticationReasons, Self.reasons + [Self.reasons[1]])
        }
    }

    /// The person chooses the merge instead, and no Leave of the old consent follows it.
    func testAMergeAfterTheConsent() async throws {
        try await beginWaiting()
        let add = try await add()
        try await pass(5 * 60)
        b.mac.transport.failNext(.send, with: .networkUnavailable)
        try await cancel()
        try await rest()
        XCTAssertNotNil(try b.mac.stored)
        advance(by: Self.day)
        try await rest()
        try assertItIs(.found)
        // What the merge's commit does for the binding.
        try b.mac.becomeMember()
        b.devices.updateSync()
        try await rest()
        XCTAssertNil(join.state)
        try await rest(b, "it syncs as a member")
        try await relaunch()
        try await rest(b, "it still does", made: b.log.count(.made))
        let isListed = try await isListed(add)
        XCTAssertTrue(isListed)
        XCTAssertEqual(b.script.authenticationReasons, Self.reasons)
    }

    /// The person has cancelled before the Add came, and it comes after the consent.
    func testAnAddAfterTheConsent() async throws {
        try await beginWaiting()
        try await pass(Self.hour)
        try await cancel()
        await quit()
        // The deadline has passed too, but nothing has been asked since.
        advance(by: Self.day)
        let add = try await add(), sends = b.log.count(.send)
        await b.launch()
        try await rest()
        try assertItIs(.found)
        XCTAssertEqual(b.log.count(.send), sends)
        let isListed = try await isListed(add)
        XCTAssertTrue(isListed)
    }

    /// An answer that is lost says nothing. What is there says whether B has left, also once the consent is over.
    func testALeaveWhoseAnswerIsLost() async throws {
        for isSaved in [true, false] {
            for (pause, isConsented) in [(TimeInterval(60), true), (Self.day, false)] {
                for relaunches in [true, false] {
                    let name = "saved: \(isSaved), consent: \(isConsented), relaunched: \(relaunches)"
                    try await beginWaiting()
                    let add = try await add()
                    try await pass(5 * 60)
                    b.mac.transport.failNext(.send, with: .networkUnavailable, after: isSaved ? 1 : 0)
                    try await cancel()
                    try await rest()
                    try assertItIs(.leaving, .failed(.networkUnavailable), name)
                    if relaunches { await quit() }
                    advance(by: pause)
                    if relaunches { await b.launch() }
                    try await rest()
                    if isSaved || isConsented { try await assertItLeft(add, name) } else { try assertItIs(.found, nil, name) }
                }
            }
        }
    }

    /// B leaves only on a list that all agree on. It says so, signs nothing, and a member can remove it.
    func testAnOpenForkKeepsItFromLeaving() async throws {
        try await start()
        let c = try await member("C")
        try await pairAgain()
        try await confirm()
        try await add()
        try await pass(5 * 60)
        try await c.coordinator.refresh()
        server.ignoresChangeTags = true
        let hold = a.hold(.send, at: .request), first = Task { try await self.rotate() }
        await hold.reached()
        _ = try await c.rotate()
        await hold.release()
        _ = try await first.value
        server.ignoresChangeTags = false
        try await pass(5 * 60)
        try assertItIs(.found)
        try await cancel()
        try await rest()
        try assertItIs(.leaving, .forkOpen)
        XCTAssertNil(try b.mac.stored)
    }

    /// With the library, the list is gone too.
    func testALeaveFromALibraryThatIsGone() async throws {
        try await beginWaiting()
        try await add()
        try await pass(5 * 60)
        b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
        try await cancel()
        try await rest()
        try assertItIs(.leaving, .failed(.networkUnavailable))
        server.deleteZone(Mac.libraryID)
        try await pass(5 * 60)
        try await assertItEnded(nil)
        XCTAssertEqual(b.log.count(.send), 0)
    }

    /// The Leave says no more than that it does not get through, until an update can read the list.
    func testALeaveThatNeedsAnUpdate() async throws {
        try await beginWaiting()
        let add = try await add()
        try await pass(5 * 60)
        let next = try await rotate(), good = try record(next.recordName)
        var newer = good
        newer.formatVersion += 1
        insert(newer)
        try await cancel()
        try await rest()
        try assertItIs(.leaving, .needsUpdate)
        insert(good)
        try await pass(Self.hour)
        try await assertItLeft(add)
    }

    // MARK: Stops

    /// The App ends while any of the calls is out, before the server has heard of it or after. After a relaunch the join
    /// goes on, and so does a new one after its end.
    func testAStopWhileACallIsOut() async throws {
        for isCancelled in [false, true] {
            let calls: [InMemorySyncTransport.Call] = isCancelled ? [.fetchRecords, .scanZone, .send] : [.fetchRecords, .scanZone]
            for call in calls {
                for point in [InMemorySyncTransport.Hold.Point.request, .reply] {
                    let name = "cancelled: \(isCancelled), \(call), \(point)"
                    try await beginWaiting()
                    let add = try await add(), hold: InMemorySyncTransport.Hold
                    if isCancelled {
                        try await pass(5 * 60)
                        hold = b.hold(call, at: point)
                        try await cancel()
                    } else {
                        hold = b.hold(call, at: point)
                        advance(by: 5 * 60)
                    }
                    await hold.reached()
                    await quit()
                    try await relaunch()
                    if isCancelled { try await assertItLeft(add, name) } else {
                        try assertItIs(.found, nil, name)
                        try await cancel()
                        try await assertItLeft(add, name)
                    }
                    // The same Mac can join again at once.
                    try manage()
                    try await pairAgain()
                    try await confirm()
                    try await self.add()
                    try await pass(5 * 60)
                    try assertItIs(.found, nil, name)
                }
            }
        }
    }
}
