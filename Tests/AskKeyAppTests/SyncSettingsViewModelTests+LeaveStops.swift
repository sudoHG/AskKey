import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends the question of a Leave, and what goes on without it.
extension SyncSettingsViewModelTests {
    /// The library as it was, with this Mac in it.
    private func assertItSyncsOn(_ a: SyncServicesMac, _ page: SyncTestPage, _ before: Set<String>, _ name: String, line: UInt = #line) async throws {
        a.log.onSend(nil)
        a.mac.clock.advance(by: SyncTransportWait.standard)
        a.devices.screenDidUnlockOrWake()
        try await quiet(a, "it syncs on: \(name)", line: line)
        XCTAssertNil(page.question, name, line: line)
        XCTAssertEqual(page.leaving, .idle, name, line: line)
        XCTAssertTrue(a.isRunning, name, line: line)
        XCTAssertEqual(statements, before, name, line: line)
    }

    /// The end of the page takes back what the person is still asked, and lets go on what they have answered. The next visit
    /// shows where that is.
    func testThePageClosesAtEachState() async throws {
        enum Step: CaseIterable { case asked, prompt, sending, unsent, leftAnyway, stopped, leaving }
        for step in Step.allCases {
            let (a, page, others) = try await openLibrary(["C"]), name = "\(step)", before = statements
            var hold: InMemorySyncTransport.Hold?, isCancelled = false, expected: SyncQuestion?
            switch step {
            case .asked: page.model.perform(.leave)
            case .prompt:
                // The system closes it then.
                a.script.authenticationResults = [.cancelled]
                a.script.duringAuthentication = {
                    page.model.pageClosed()
                    isCancelled = Task.isCancelled
                }
                leave(page)
                try await until("the prompt is closed") { isCancelled }
            case .sending:
                // That lasts only for a moment. What waits for the change runs before the Leave goes on.
                let closed = expectation(description: "the page closes while it looks for what is unsent")
                withObservationTracking { _ = page.leaving } onChange: {
                    Task { @MainActor in
                        XCTAssertEqual(page.leaving, .sending(SyncUnconfirmed()))
                        page.model.pageClosed()
                        closed.fulfill()
                    }
                }
                hold = a.hold(.send, at: .request)
                leave(page)
                await fulfillment(of: [closed], timeout: 20)
                await hold?.reached()
                expected = Self.leaves
            case .unsent: try await leaveWithUnsent(a, page)
            case .leftAnyway:
                try await leaveWithUnsent(a, page)
                a.log.onSend(nil)
                hold = a.hold(.send, at: .request)
                page.model.perform(.leaveAnyway)
                await hold?.reached()
                expected = Self.unsent(["SYNTHETIC-NEW"], isRunning: true)
            case .stopped: try await leaveInVain(a, page)
            case .leaving:
                hold = a.hold(.send, at: .request)
                leave(page)
                await hold?.reached()
                XCTAssertEqual(page.leaving, .leaving)
                expected = Self.leaves
            }
            page.model.pageClosed()
            page.model.pageOpened(in: page.window)
            XCTAssertEqual(page.question, expected, name)
            await hold?.release()
            if expected == nil {
                try await assertItSyncsOn(a, page, before, name)
            } else {
                try await assertItHasLeft(a, page, others[0], name)
            }
        }
    }

    /// A try may need another consent. While the system asks for it, the end of the page is **Cancel** too, whatever the person
    /// then answers.
    func testThePageClosesWhileTheSystemAsksAgain() async throws {
        let (a, page, _) = try await openLibrary(["C"]), before = statements
        a.log.onSend { $0.hasStatement ? .init(error: .timedOut, isSaved: false) : nil }
        leave(page)
        try await until("it has stopped") { page.leaving == .stopped(.failed(.timedOut)) }
        a.log.onSend(nil)
        // The gate closes and opens, and what the Leave held back goes ahead of it.
        a.mac.backend.signalAccountChange()
        try await rest(a, "another coordinator runs", made: 2)
        try a.mac.change("SYNTHETIC-A", to: "synthetic-edit")
        try await rest(a, "the change is there", made: 2)
        XCTAssertEqual(page.questionRow?.buttons, ["Cancel", "Try Again", "Leave Anyway"])
        var isCancelled = false
        a.script.duringAuthentication = {
            XCTAssertEqual(page.question, Self.leaves)
            page.model.pageClosed()
            for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
            isCancelled = Task.isCancelled
        }
        page.model.perform(.confirm)
        try await until("the prompt is closed") { isCancelled }
        page.model.pageOpened(in: page.window)
        try await assertItSyncsOn(a, page, before, "asked again")
        XCTAssertEqual(a.prompts, 2)
    }

    /// Something stops it while nobody looks. The next visit asks.
    func testALeaveThatStopsWithoutThePage() async throws {
        let (a, page, others) = try await openLibrary(["C"]), (stream, gate) = AsyncStream.makeStream(of: Void.self)
        a.log.onSend { batch in
            guard batch.hasStatement else { return nil }
            for await _ in stream { break }
            return .init(error: .networkUnavailable, isSaved: false)
        }
        leave(page)
        try await until("the Leave is on its way") { page.leaving == .leaving }
        page.model.pageClosed()
        gate.yield()
        try await until("it has stopped") { page.leaving == .stopped(.failed(.networkUnavailable)) }
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.question, Self.didNotLeave)
        a.log.onSend(nil)
        a.mac.clock.advance(by: SyncTransportWait.standard)
        await settle(a)
        XCTAssertEqual(page.question, Self.didNotLeave, "it waits for the person")
        page.model.perform(.confirm)
        try await assertItHasLeft(a, page, others[0])
    }

    /// It has left while nobody looked, and there is nothing more to say.
    func testALeaveThatEndsWithoutThePage() async throws {
        let (a, page, others) = try await openLibrary(["C"]), hold = a.hold(.send, at: .request)
        leave(page)
        await hold.reached()
        page.model.pageClosed()
        await hold.release()
        try await until("it has left") { page.leaving == .left }
        page.model.pageOpened(in: page.window)
        XCTAssertNil(page.question)
        try await assertItHasLeft(a, page, others[0])
    }

    /// **Cancel** and the end of the session take back every step, also one that runs.
    func testACancelAtEachState() async throws {
        for endsSession in [false, true] {
            for step in ["prompt", "leaving", "unsent", "stopped"] {
                let (a, page, _) = try await openLibrary(["C"]), name = "\(step), session: \(endsSession)", before = statements
                func takeBack() { if endsSession { page.window.hasManagementSession = false } else { page.model.perform(.cancel) } }
                var hold: InMemorySyncTransport.Hold?, isCancelled = false
                switch step {
                case "prompt":
                    a.script.authenticationResults = [.cancelled]
                    a.script.duringAuthentication = {
                        takeBack()
                        for _ in 0..<200 where page.question != nil { await Task.yield() }
                        isCancelled = Task.isCancelled
                    }
                    leave(page)
                    try await until("the prompt is closed: \(name)") { isCancelled }
                case "leaving":
                    // The head is the first that is sent.
                    hold = a.hold(.send, at: .request)
                    leave(page)
                    await hold?.reached()
                    XCTAssertEqual(page.leaving, .leaving, name)
                case "unsent": try await leaveWithUnsent(a, page)
                default: try await leaveInVain(a, page)
                }
                if step != "prompt" { takeBack() }
                try await until("the question closes: \(name)") { page.question == nil && page.leaving == .idle }
                await hold?.release()
                try await assertItSyncsOn(a, page, before, name)
            }
        }
    }

    func testTheVaultsSessionEndsUnderTheQuestion() async throws {
        for action in [SyncGroupAction.confirm, .leaveAnyway, .leaveHereOnly] {
            let (a, page, _) = try await openLibrary(["C"]), name = "\(action)"
            switch action {
            case .leaveAnyway: try await leaveWithUnsent(a, page)
            case .leaveHereOnly: try await leaveInVain(a, page)
            default: page.model.perform(.leave)
            }
            let prompts = a.prompts
            a.mac.vault.endManagementSession()
            page.model.perform(action)
            XCTAssertNil(page.question, name)
            XCTAssertFalse(page.window.hasManagementSession, "the page locks: \(name)")
            XCTAssertEqual(a.prompts, prompts, name)
            XCTAssertEqual(page.leaving, .idle, name)
        }
    }

    /// The service calls off the attempt without an answer from the page.
    func testACancelledLeaveDoesNotAskAgain() async throws {
        for closes in [false, true] {
            let (a, page, _) = try await openLibrary(["C"])
            let hold = a.hold(.send, at: .request)
            leave(page)
            await hold.reached()
            await settle(a)
            if closes { page.model.pageClosed() }
            a.devices.syncLeaving?.cancel()
            if closes { page.model.pageOpened(in: page.window) }
            await settle(a)
            XCTAssertNil(page.question, "closed: \(closes)")
            await hold.release()
        }
    }

    func testLeavingLosesItsRowWhenTheVaultLocks() async throws {
        for stopped in [false, true] {
            let (a, page, _) = try await openLibrary(["C"])
            if stopped { try await leaveInVain(a, page) } else { page.model.perform(.leave) }
            XCTAssertNotNil(page.questionRow)
            a.mac.vault.lock()
            a.sync.compare()
            try await until("the row is gone") { page.questionRow == nil }
            await settle(a)
            XCTAssertNil(page.question, "stopped: \(stopped)")
            XCTAssertEqual(page.leaving, .idle)
        }
    }

    func testAForkWhileTheLeaveStillSends() async throws {
        let (a, page, others) = try await openLibrary(["C", "D"]), c = others[0], d = others[1]
        try await leaveWithUnsent(a, page)
        _ = try await fork(d, { try await d.rotate() }, { try await c.rotate() })
        try await wakeAfterFetch(a)
        try await until("the person must choose first") { page.asksForTheList && page.question == nil && page.leaving == .idle }
    }

    func testThisMacIsRemovedDuringTheLeavePrompt() async throws {
        let (a, page, others) = try await openLibrary(["C"])
        let (stream, gate) = AsyncStream.makeStream(of: Void.self)
        var isCancelled = false
        defer {
            gate.finish()
            a.script.duringAuthentication = nil
        }
        a.script.duringAuthentication = {
            for await _ in stream { break }
            isCancelled = Task.isCancelled
        }
        leave(page)
        try await until("the system asks") { a.prompts == 1 }
        try await others[0].remove(a.mac.admission)
        try await wakeAfterFetch(a)
        try await until("this Mac is out") { page.values.state == .ended(.removed) }
        try await until("the prompt is cancelled") { isCancelled }
        XCTAssertNil(page.question)
    }

    /// Another Mac removes this one, and the group says which.
    func testThisMacIsRemovedInstead() async throws {
        for step in ["asked", "unsent", "leaving", "stopped"] {
            let (a, page, others) = try await openLibrary(["C"])
            var hold: InMemorySyncTransport.Hold?
            switch step {
            case "asked": page.model.perform(.leave)
            case "unsent": try await leaveWithUnsent(a, page)
            case "leaving":
                hold = a.hold(.send, at: .request)
                leave(page)
                await hold?.reached()
            default: try await leaveInVain(a, page)
            }
            try await others[0].remove(a.mac.admission)
            await hold?.release()
            a.mac.clock.advance(by: SyncTransportWait.standard)
            a.devices.screenDidUnlockOrWake()
            try await until("the question closes: \(step)") { page.values.state == .ended(.removed) && page.question == nil && page.leaving == .idle }
            try await until("the group says who did it: \(step)") {
                if case .notice("“C” removed this Mac from sync.", _, _)? = page.rows.first { true } else { false }
            }
        }
    }

    /// What the question rests on goes: at a fork the person has to choose first.
    func testAForkClosesTheQuestion() async throws {
        for isAsked in [true, false] {
            let (a, page, others) = try await openLibrary(["C", "D"]), c = others[0], d = others[1], name = "asked before: \(isAsked)"
            if isAsked { page.model.perform(.leave) }
            _ = try await fork(d, { try await d.rotate() }, { try await c.rotate() })
            a.devices.screenDidUnlockOrWake()
            try await until("the fork is here: \(name)") { a.status?.freeze == .fork }
            if !isAsked { page.model.perform(.leave) }
            page.model.perform(.confirm)
            try await until("the question closes: \(name)") { page.question == nil }
            XCTAssertTrue(page.asksForTheList, "the group says why: \(name)")
            XCTAssertEqual(a.prompts, 0, name)
            XCTAssertEqual(page.leaving, .idle, name)
        }
    }
}
