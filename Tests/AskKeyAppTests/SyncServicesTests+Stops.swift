import AskKeyDevicesTestSupport
import AskKeyTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends credential sync while the App runs, what does not, and what comes while it ends.
extension SyncServicesTests {
    private enum Stop: CaseIterable { case account, gate, erase, reset, quit }

    /// In the middle of a fetch, and of a send, whose call goes on until its answer is here: what it learns after the stop
    /// is not written, and the next start goes on from what was committed before.
    func testNothingIsWrittenAfterAStop() async throws {
        for stop in Stop.allCases {
            for isSend in [false, true] {
                try await closeServices()
                try await startOver()
                try await assertNothingIsWritten(after: stop, inASend: isSend)
            }
        }
    }

    private func assertNothingIsWritten(after stop: Stop, inASend isSend: Bool) async throws {
        let name = "\(stop) in a \(isSend ? "send" : "fetch")", (a, b) = try await launched()
        let hold = b.hold(isSend ? .send : .fetch, ignoringCancel: true)
        if isSend {
            try b.mac.create("SYNTHETIC-NEW")
        } else {
            try a.create("SYNTHETIC-NEW")
            try await a.sync()
            b.devices.screenDidUnlockOrWake()
        }
        await hold.reached()
        let rows = try b.mac.rows(), items = b.mac.syncKeychainItems, schedule = try XCTUnwrap(b.sync.running?.schedule)
        var reset: Task<Bool, Never>?
        var expected = SyncServicesState.waiting(.unknown)
        switch stop {
        case .account:
            b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            b.mac.backend.signalAccountChange()
            expected = .waiting(.accountChanged)
        case .gate:
            b.mac.vault.deviceAccess.invalidateAccount()
        case .erase:
            try await b.erase()
            expected = .undetermined
        case .reset:
            b.devices.identityBecameUnusable()
            reset = Task { await b.devices.resetIdentity() }
        case .quit:
            b.devices.stop()
        }
        if [.erase, .reset, .quit].contains(stop) { XCTAssertNil(b.sync.running, "at once: \(name)") }
        try await until("it has stopped: \(name)") { b.state == expected }
        for _ in 0..<50 { await Task.yield() }

        if stop == .erase {
            for _ in 0..<2 {
                XCTAssertFalse(FileManager.default.fileExists(atPath: b.mac.vault.libraryDirectory.path), name)
                XCTAssertEqual(b.mac.library.keys.deviceItems.count, 0, name)
                XCTAssertNil(b.mac.library.keys.appKey, name)
                XCTAssertEqual(b.state, .undetermined, name)
                await hold.release()
                await settle(b)
            }
            return
        }
        // The reset waits as well.
        XCTAssertEqual(try b.mac.rows(), rows, name)
        await hold.release()
        await settle(b)
        XCTAssertEqual(b.log.count(.made), 1, name)
        let isStopped = await schedule.isStopped
        XCTAssertTrue(isStopped, name)
        if let reset {
            let isReset = await reset.value
            XCTAssertTrue(isReset, name)
            // The reset ends the binding and deletes the transport's state and every envelope. No other row changes.
            let binding = #"sync_state "binding" "#, deleted = [#"sync_state "transport" "#, "sync_envelopes "]
            XCTAssertEqual(rows.count { $0.hasPrefix(binding) }, 1, name)
            for row in deleted { XCTAssertTrue(rows.contains { $0.hasPrefix(row) }, "\(row): \(name)") }
            XCTAssertEqual(try b.mac.rows().filter { !$0.hasPrefix(binding) },
                           rows.filter { row in !([binding] + deleted).contains { row.hasPrefix($0) } }, name)
            try await until("the state says so: \(name)") { b.state == .ended(.reset) }
            await b.quit()
            await b.launch()
            try await until("and after a launch: \(name)") { b.state == .ended(.reset) }
            XCTAssertEqual(b.log.count(.made), 1, name)
            return
        }
        XCTAssertEqual(try b.mac.rows(), rows, name)
        XCTAssertEqual(b.mac.syncKeychainItems, items, name)

        b.mac.backend.accountState = .available(userRecordName: Mac.account)
        if stop == .quit { await b.launch() } else { await b.devices.accountMayHaveChanged() }
        try await rest(b, "it goes on: \(name)", made: 2)
        for _ in 0..<2 { try await a.sync() }
        XCTAssertEqual(try a.credentials, try b.mac.credentials, name)
        XCTAssertEqual(try a.credentials.count, 3, name)
    }

    // MARK: One at a time

    /// What asks again while nothing has changed leaves them as they are, and a send that runs goes on. Only the system's
    /// notice of another account closes the gate, which ends them, also when the account is the same after all.
    func testOneTransportServesUntilTheGateCloses() async throws {
        let (a, b) = try await launched(), generation = b.mac.vault.deviceAccess.generation
        let hold = b.hold(.send)
        try b.mac.create("SYNTHETIC-NEW")
        await hold.reached()
        let cancels = b.log.count(.cancel), checks = b.mac.backend.accountChecks
        for _ in 0..<3 {
            b.devices.screenDidUnlockOrWake()
            b.devices.managementWindowDidOpen()
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: b.mac.identity.base.deviceID))
            await b.devices.devicesOpened()
            await b.devices.refreshAccount()
            await settle(b)
        }
        XCTAssertGreaterThanOrEqual(b.mac.backend.accountChecks, checks + 3)
        XCTAssertEqual(b.log.count(.made), 1)
        XCTAssertEqual(b.log.count(.cancel), cancels)
        XCTAssertEqual(b.mac.vault.deviceAccess.generation, generation)
        await hold.release()
        try await rest(b, "it is sent")
        XCTAssertEqual(b.log.count(.made), 1)

        b.mac.backend.signalAccountChange()
        try await rest(b, "the next one syncs", made: 2)
        await settle(b)
        XCTAssertEqual(b.log.count(.made), 2)
        try await a.sync()
        XCTAssertEqual(try a.credentials, try b.mac.credentials)
    }

    /// The library is opened again whenever management is unlocked, which ends the connection that a comparison may be reading
    /// over. That says nothing about the binding.
    func testAnUnlockLeavesWhatRuns() async throws {
        let (_, b) = try await launched(), vault = b.mac.vault, isDone = OSAllocatedUnfairLock(initialState: false)
        let unlocks = Task.detached {
            defer { isDone.withLock { $0 = true } }
            for _ in 0..<40 { try vault.unlock() }
        }
        while !isDone.withLock({ $0 }) {
            b.devices.updateSync()
            XCTAssertTrue(b.isRunning, "\(b.state)")
            await Task.yield()
        }
        try await unlocks.value
        XCTAssertEqual(b.log.count(.made), 1)
    }

    /// The next ones are made once the call that was cut off has returned, however often the gate closed and opened
    /// meanwhile, also when it did both before the main actor heard of it, and also when nothing else asks by then. A call
    /// that a trigger started says so when it ends; one of a flow's own does not.
    func testTheNextWaitForTheCallThatWasCutOff() async throws {
        let (_, b) = try await launched()
        for (made, isTriggered) in [(2, true), (3, false)] {
            let hold = b.hold(.fetch, ignoringCancel: true), coordinator = try XCTUnwrap(b.sync.running?.coordinator)
            let fetch = isTriggered ? nil : Task { try? await coordinator.refresh() }
            if isTriggered { b.devices.screenDidUnlockOrWake() }
            await hold.reached()
            for _ in 0..<3 {
                b.mac.reopenGate()
                b.devices.updateSync()
            }
            XCTAssertNil(b.sync.running)
            await hold.cancelled()
            async let check: Void = b.devices.accountMayHaveChanged()
            async let other: Void = b.devices.accountMayHaveChanged()
            _ = await (check, other)
            b.devices.screenDidUnlockOrWake()
            for _ in 0..<200 { await Task.yield() }
            XCTAssertEqual(b.log.count(.made), made - 1)
            XCTAssertEqual(b.state, .waiting(.unknown))
            // What a person must end is said without waiting for it.
            b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            await b.devices.accountMayHaveChanged()
            try await until("it is another account") { b.state == .waiting(.accountChanged) }
            b.mac.backend.accountState = .available(userRecordName: Mac.account)
            await b.devices.accountMayHaveChanged()
            try await until("it is the library's") { b.state == .waiting(.unknown) }
            for _ in 0..<200 { await Task.yield() }
            await hold.release()
            await fetch?.value
            try await rest(b, "the next one syncs", made: made)
            await settle(b)
            XCTAssertEqual(b.log.count(.made), made)
        }
    }

    /// An erase while an account check is out and the Mac wakes: the check's answer starts nothing.
    func testAnEraseDuringAnAccountCheckAndAWake() async throws {
        let (_, b) = try await launched(), gate = AsyncStream<Void>.makeStream(), checks = b.mac.backend.accountChecks
        b.mac.backend.accountAnswerGate = { for await _ in gate.stream {} }
        b.mac.backend.signalAccountChange()
        try await until("the check is out") { b.mac.backend.accountChecks > checks }
        b.devices.screenDidUnlockOrWake()
        try await b.erase()
        try await until("the library is gone") { b.state == .undetermined }
        b.devices.screenDidUnlockOrWake()
        gate.continuation.finish()
        await b.devices.devicesOpened()
        await settle(b)
        XCTAssertEqual(b.state, .undetermined)
        XCTAssertEqual(b.log.count(.made), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.mac.vault.libraryDirectory.path))
    }

    /// Also on a Mac that waits, whose gate is closed already.
    func testAnEraseWhileTheMacWaits() async throws {
        let (_, b) = try await members()
        b.mac.backend.accountState = .noAccount
        await b.launch()
        try await until("nobody is signed in") { b.state == .waiting(.noAccount) }
        await settle(b)
        try await b.erase()
        try await until("the library is gone") { b.state == .undetermined }
        XCTAssertEqual(b.log.events, [])
    }

    /// What a flow does with the news may take its time. Neither a comparison nor a step of another flow waits for it.
    func testAFlowThatTakesItsTimeHoldsNothingUp() async throws {
        let (_, b) = try await launched(), gate = SyncGate(), hasStepped = Flag()
        b.sync.onNews.append { await gate.pass() }
        b.sync.compare()
        await gate.arrived()
        let step = Task {
            try await b.sync.withCoordinator { _ in }
            _ = hasStepped.raise()
        }
        try await until("the step has ended") { hasStepped.isRaised }
        try await step.value
        b.mac.backend.signalAccountChange()
        try await rest(b, "another coordinator has synced", made: 2)
        await gate.open()
    }

    // MARK: A wait

    /// What CloudKit or the network asked for holds for the next coordinator too: a gate that closes and opens again ends no
    /// wait, whatever triggers come. At its end the fetch comes by itself.
    func testAWaitOutlivesTheGate() async throws {
        for (error, length) in [(SyncTransportError.rateLimited(retryAfter: 120), 120.0), (.networkUnavailable, 30)] {
            try await closeServices()
            try await startOver()
            let (a, b) = try await launched()
            b.mac.transport.failNext(.fetch, with: error)
            b.devices.screenDidUnlockOrWake()
            try await until("it must wait") { b.status?.fetchFailure == error }
            await settle(b)
            try a.create("SYNTHETIC-NEW")
            try await a.sync()
            try b.mac.create("SYNTHETIC-OWN")
            let events = b.log.events.filter { $0 != .cancel }
            b.mac.clock.advance(by: 5)
            b.mac.backend.signalAccountChange()
            try await until("the next one runs") { b.isRunning && b.log.count(.made) == 2 }
            b.devices.screenDidUnlockOrWake()
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
            b.mac.clock.advance(by: length - 6)
            await settle(b)
            XCTAssertEqual(b.log.events.filter { $0 != .cancel }, events + [.made], "\(error)")
            b.mac.clock.advance(by: 1)
            try await rest(b, "it goes on after: \(error)", made: 2) { try b.mac.credentials.count == 4 }
        }
    }

    /// The wait of the last library says nothing about the next one.
    func testAnotherBindingHasNoWait() async throws {
        let (_, b) = try await launched()
        b.mac.transport.failNext(.fetch, with: .rateLimited(retryAfter: 120))
        b.devices.screenDidUnlockOrWake()
        try await until("it must wait") { b.status?.fetchFailure != nil }
        await settle(b)
        try b.mac.vault.store.writeSyncTables { try $0.endBinding(.left) }
        b.devices.updateSync()
        try await until("it has ended") { b.state == .ended(.left) }
        await settle(b)
        server.deleteZone(Mac.libraryID)
        try await b.mac.found()
        await b.mac.coordinator.stop()
        b.devices.updateSync()
        // One was the founding's own.
        try await rest(b, "it syncs at once", made: 3)
    }

    // MARK: A reset

    /// It deletes nothing before the call that was cut off has returned. Then one of two goes through.
    func testAResetWaitsForTheCallThatWasCutOff() async throws {
        let (_, b) = try await launched(), hold = b.hold(.fetch, ignoringCancel: true)
        b.devices.screenDidUnlockOrWake()
        await hold.reached()
        b.devices.identityBecameUnusable()
        let resets = [Task { await b.devices.resetIdentity() }, Task { await b.devices.resetIdentity() }]
        await b.devices.devicesOpened()
        b.devices.screenDidUnlockOrWake()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNotNil(b.mac.library.keys.deviceItems[.identityV2])
        XCTAssertEqual(try b.mac.vault.syncBinding()?.isMember, true)
        await hold.release()
        var results: [Bool] = []
        for reset in resets { results.append(await reset.value) }
        XCTAssertEqual(results.count { $0 }, 1)
        try await until("the state says so") { b.state == .ended(.reset) }
        XCTAssertNil(b.mac.library.keys.deviceItems[.identityV2])
        XCTAssertEqual(b.devices.availability, .ready)
        XCTAssertEqual(b.log.count(.made), 1)
    }

    /// An erase while a reset waits: the reset finds nothing to reset any more, and writes nothing.
    func testAnEraseWhileAResetWaits() async throws {
        let (_, b) = try await launched(), hold = b.hold(.fetch, ignoringCancel: true)
        b.devices.screenDidUnlockOrWake()
        await hold.reached()
        b.devices.identityBecameUnusable()
        let resets = [Task { await b.devices.resetIdentity() }, Task { await b.devices.resetIdentity() }]
        for _ in 0..<50 { await Task.yield() }
        try await b.erase()
        let issue = b.devices.lastIssue
        await hold.release()
        for reset in resets {
            let isReset = await reset.value
            XCTAssertFalse(isReset)
        }
        await settle(b)
        XCTAssertEqual(b.devices.availability, .ready)
        XCTAssertEqual(b.devices.lastIssue, issue)
        XCTAssertEqual(b.state, .undetermined)
        XCTAssertEqual(b.mac.library.keys.deviceItems.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.mac.vault.libraryDirectory.path))
        XCTAssertEqual(b.log.count(.made), 1)
    }

    // MARK: The end of the binding

    /// Another Mac removed this one: the fetch that finds it out is the last call, also after a new launch.
    func testARemovedMacEnds() async throws {
        let (a, b) = try await launched()
        try await a.remove(b.mac.admission)
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
        try await until("it has ended") { b.state == .ended(.removed) }
        await settle(b)
        let events = b.log.events, rows = try b.mac.rows(without: ["credentials"])
        for isRelaunched in [false, true] {
            if isRelaunched {
                await b.quit()
                await b.launch()
            }
            b.devices.screenDidUnlockOrWake()
            b.devices.managementWindowDidOpen()
            b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
            _ = try b.mac.vault.purgeExpiredRecycledCredentials()
            await b.devices.accountMayHaveChanged()
            await settle(b)
            XCTAssertEqual(b.state, .ended(.removed))
            XCTAssertEqual(b.log.events.filter { $0 != .cancel }, events.filter { $0 != .cancel })
            XCTAssertEqual(try b.mac.rows(without: ["credentials"]), rows)
        }
    }
}
