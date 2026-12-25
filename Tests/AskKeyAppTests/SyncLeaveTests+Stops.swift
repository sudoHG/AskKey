import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A Leave that does not get through at once: the person tries again under the same authentication, or the flow ends and
/// nothing of it is sent any more.
extension SyncLeaveTests {
    private func leave(_ c: SyncServicesMac) throws -> SyncStatement { try SyncStatement(bytes: XCTUnwrap(try c.mac.stored)) }
    private func heads(_ c: SyncServicesMac) throws -> SyncHead? { try c.mac.keptHead(c.mac.admission) }

    // MARK: Trying again

    /// The answer to the Leave is lost. The next try sends the same one, or finds it on the chain, and makes no other head.
    func testASecondTryAfterALostAnswer() async throws {
        for isSaved in [false, true] {
            try await closeServices()
            try await startOver()
            let (c, others) = try await launched(), leaving = try leaving(c), name = "saved: \(isSaved)"
            c.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: isSaved) : nil }
            try await leaving.begin()
            try await until("it has stopped: \(name)") { leaving.state == .stopped(.failed(.timedOut)) }
            let first = try leave(c), head = try heads(c)
            XCTAssertNotNil(head, name)
            // While the Leave may still go, neither a change nor a head does.
            c.log.onSend(nil)
            let sends = c.log.count(.send)
            try c.mac.change("SYNTHETIC-C", to: "synthetic-late")
            c.mac.clock.advance(by: 60)
            if !isSaved {
                await settle(c)
                XCTAssertEqual(c.log.count(.send), sends, name)
                XCTAssertEqual(leaving.state, .stopped(.failed(.timedOut)), name)
            }
            leaving.tryAgain()
            try await assertItHasLeft(c, others, own: Self.withC("synthetic-late"), name)
            XCTAssertTrue(statements.contains(first.recordName.text), name)
            XCTAssertEqual(try others[0].keptHead(c.mac.admission), head, name)
        }
    }

    /// The chain has moved meanwhile, so the first Leave can never be on it. What it held back is sent, and then a new head and
    /// a new Leave follow by themselves.
    func testASecondTryAfterTheChainHasMoved() async throws {
        let (c, others) = try await launched(), leaving = try leaving(c)
        c.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: false) : nil }
        try await leaving.begin()
        try await until("it has stopped") { leaving.state == .stopped(.failed(.timedOut)) }
        let first = try leave(c), head = try heads(c)
        c.log.onSend(nil)
        try await others[0].rotate()
        try c.mac.change("SYNTHETIC-C", to: "synthetic-edit")
        leaving.tryAgain()
        let all = Self.withC("synthetic-edit")
        try await assertItHasLeft(c, others, own: all, theirs: all)
        XCTAssertFalse(statements.contains(first.recordName.text))
        XCTAssertNotEqual(try others[0].keptHead(c.mac.admission), head)
    }

    /// The head cannot be saved, so no Leave is signed: without one, the others would hold back what this Mac wrote last.
    func testAHeadThatCannotBeSaved() async throws {
        for error in [SyncTransportError.networkUnavailable, .other, .timedOut] {
            try await closeServices()
            try await startOver()
            let (c, others) = try await launched(), leaving = try leaving(c), before = statements
            c.log.onSend { $0.hasHead ? .init(error: error, isSaved: false) : nil }
            try await leaving.begin()
            try await until("it has stopped: \(error)") { leaving.state == .stopped(.failed(error)) }
            XCTAssertNil(try c.mac.stored)
            XCTAssertEqual(statements, before)
            c.log.onSend(nil)
            c.mac.clock.advance(by: 60)
            leaving.tryAgain()
            try await assertItHasLeft(c, others, "\(error)")
        }
    }

    /// iCloud is full when the head goes. It cannot go on then, and the person can end it on this Mac.
    func testAStorageThatIsFullByThen() async throws {
        let (c, _) = try await launched(), leaving = try leaving(c), before = statements
        c.log.onSend { _ in .init(error: .quotaExceeded, isSaved: false) }
        try await leaving.begin()
        try await until("it has stopped") { leaving.state == .stopped(.cannotGoOn(.storageFull)) }
        let sends = c.log.count(.send)
        await leaving.endOnThisMac()
        XCTAssertEqual(leaving.state, .endedOnThisMac(leavesEntry: true))
        try await until("sync has ended") { c.state == .ended(.left) }
        XCTAssertEqual(c.log.count(.send), sends)
        XCTAssertEqual(statements, before)
        assertOnePrompt(c)
    }

    // MARK: The flow ends

    /// The window closes, or the session ends, while the Leave waits for a second try. It is not sent any more, and this Mac
    /// syncs as before. If CloudKit has it after all, this Mac has left with the next read.
    func testAnEndedFlowSendsNothing() async throws {
        for isSaved in [false, true] {
            for closes in [false, true] {
                try await closeServices()
                try await startOver()
                let (c, others) = try await launched(), leaving = try leaving(c), name = "saved: \(isSaved), closes: \(closes)"
                c.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: isSaved) : nil }
                try await leaving.begin()
                try await until("it has stopped: \(name)") { leaving.state == .stopped(.failed(.timedOut)) }
                let first = try leave(c)
                c.log.onSend(nil)
                if closes {
                    c.mac.vault.endManagementSession()
                    await c.devices.managementSessionEnded()
                } else { leaving.cancel() }
                XCTAssertEqual(leaving.state, .idle, name)
                leaving.tryAgain()
                XCTAssertEqual(leaving.state, .idle, name)
                if isSaved {
                    c.devices.screenDidUnlockOrWake()
                    try await until("it has left: \(name)") { c.state == .ended(.left) }
                    continue
                }
                try c.mac.vault.beginManagementSession(using: .allow)
                try c.mac.change("SYNTHETIC-C", to: "synthetic-edit")
                c.mac.clock.advance(by: 60)
                c.devices.screenDidUnlockOrWake()
                try await until("the change is there: \(name)") {
                    try await others[0].sync()
                    return try others[0].credentials.contains("SYNTHETIC-C = synthetic-edit, ask")
                }
                XCTAssertTrue(c.isRunning, name)
                XCTAssertFalse(statements.contains(first.recordName.text), name)
                // It never fits again once another statement has come, and then it goes.
                try await others[0].rotate()
                c.devices.screenDidUnlockOrWake()
                try await until("it is let go: \(name)") { try c.mac.stored == nil }
                assertOnePrompt(c, name)
            }
        }
    }

    /// The window closes while this Mac still sends. The upload goes on, and nothing else happens.
    func testAFlowThatEndsWhileItSends() async throws {
        let (c, others) = try await launched(), hold = c.hold(.send, at: .request), before = statements
        try c.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        try await leaving(c).begin()
        try await unconfirmed(c, ["SYNTHETIC-NEW"])
        c.script.managementActive = false
        c.mac.clock.advance(by: 60)
        try await until("the flow has ended") { try leaving(c).state == .idle }
        await hold.release()
        try await rest(c, "the change is sent")
        try await others[0].sync()
        XCTAssertEqual(try others[0].credentials, Self.shared + ["SYNTHETIC-NEW = synthetic-value, ask"])
        XCTAssertEqual(statements, before)
    }

    /// The App quits while the Leave is out. After the relaunch nobody goes on with it.
    func testARelaunchSendsNothing() async throws {
        for isSaved in [false, true] {
            try await closeServices()
            try await startOver()
            let (c, _) = try await launched(), name = "saved: \(isSaved)", before = statements
            let isOut = expectation(description: name)
            c.log.onSend { batch in
                guard batch.hasStatement else { return nil }
                isOut.fulfill()
                return .init(error: .timedOut, isSaved: isSaved)
            }
            try await leaving(c).begin()
            await fulfillment(of: [isOut], timeout: 20)
            try await launchAgain(c)
            c.log.onSend(nil)
            if isSaved {
                try await until("it has left") { c.state == .ended(.left) }
            } else {
                try await until("it syncs") { c.status?.hasFetched == true }
                await settle(c)
                XCTAssertTrue(c.isRunning)
                XCTAssertEqual(statements, before)
            }
            XCTAssertEqual(try leaving(c).state, .idle, name)
            assertOnePrompt(c, name)
        }
    }

    // MARK: Refused beforehand

    /// Before the first fetch has ended, and at an open fork, nobody is asked, and the reason is said.
    func testWhatIsRefusedBeforeThePrompt() async throws {
        let macs = try await synced(["A", "B", "C"]), c = services(on: macs[2])
        c.log.fetchError = .networkUnavailable
        await c.launch()
        try await until("the fetch has failed") { c.status?.fetchFailure == .networkUnavailable }
        await assertThrows(SyncLeaveObstacle.notFetched) { try await leaving(c).begin() }
        c.log.fetchError = nil
        c.mac.clock.advance(by: 60)
        c.devices.screenDidUnlockOrWake()
        try await until("it may leave") { try leaving(c).way == .leave }

        let d = try mac("D")
        try await fork(macs[0], { try await macs[0].add(d) }, { try await macs[1].rotate() })
        c.devices.screenDidUnlockOrWake()
        try await until("the fork is here") { c.status?.freeze == .fork }
        await assertThrows(SyncLeaveObstacle.forkOpen) { try await leaving(c).begin() }
        XCTAssertEqual(c.script.authenticationReasons, [])
        XCTAssertEqual(try leaving(c).state, .idle)
    }

    /// The person declines, or closes the window while the system asks. Nothing begins, and the next try asks again.
    func testAPromptWithoutAnAnswer() async throws {
        let (c, _) = try await launched(), leaving = try leaving(c), before = statements
        c.script.authenticationResults = [.cancelled, .failed]
        for _ in 0..<2 { await assertThrows(SyncLeaveObstacle.notAuthenticated) { try await leaving.begin() } }
        c.script.duringAuthentication = { leaving.cancel() }
        await assertThrows(SyncLeaveObstacle.notAuthenticated) { try await leaving.begin() }
        c.script.duringAuthentication = { c.mac.vault.endManagementSession() }
        await assertThrows(SyncLeaveObstacle.notAuthenticated) { try await leaving.begin() }
        await settle(c)
        XCTAssertEqual(leaving.state, .idle)
        XCTAssertNil(try c.mac.stored)
        XCTAssertEqual(statements, before)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
    }
}
