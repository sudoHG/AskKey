import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A restore that stops between any two steps: before the swap this Mac is as it was, and after it the founding goes on from
/// where it was. Never is there a second new library.
extension SyncRestoreSwapTests {
    private enum Step: CaseIterable { case typing, reading, previewed, authenticating, readingAgain }

    /// The App ends, another account signs in, the gate closes, or the management session ends.
    func testAStopBeforeTheSwap() async throws {
        for step in Step.allCases {
            for interruption in Interruption.allCases {
                let name = "\(step), \(interruption.rawValue)"
                try await startOver()
                _ = try await library()
                let app = try await openApp(), flow = try begin()
                try await reach(step, in: flow, interruptedBy: interruption)
                try assertNothingIsReplaced(name)
                // Nobody has asked for any account's libraries while the person types.
                if let end = step == .typing && interruption == .account ? nil : interruption.end {
                    XCTAssertEqual(flow.phase, .ended(end), name)
                    XCTAssertNil(flow.failure, name)
                    XCTAssertEqual(flow.key, "", name)
                    XCTAssertNil(app.devices.syncRestore, name)
                    try await goOn(after: interruption)
                    let next = try begin()
                    _ = try await previewed(next)
                    await next.restore()
                    assertIsRestored(next, name)
                } else {
                    XCTAssertTrue(app.devices.syncRestore === flow, name)
                    XCTAssertEqual(flow.key, written.groupedText, name)
                    XCTAssertEqual(flow.failure, step == .typing || step == .previewed ? nil : .failed(.stalePermit), name)
                    try await goOn(after: interruption)
                    if flow.phase == .key { _ = try await previewed(flow) }
                    await flow.restore()
                    assertIsRestored(flow, name)
                }
                try await assertItIsFounded(with: [Self.one], name)
            }
        }
    }

    private func reach(_ step: Step, in flow: SyncRestoreFlow, interruptedBy interruption: Interruption) async throws {
        let app = app!
        switch step {
        case .typing:
            flow.key = written.groupedText
            try await interrupt(interruption)
        case .reading:
            var hold: InMemorySyncTransport.Hold?
            app.prepare { _ in hold = app.hold(.scanZone) }
            let finding = Task { await self.find(in: flow) }
            try await until("it reads") { hold != nil }
            await hold?.reached()
            try await interrupt(interruption)
            await hold?.release()
            await finding.value
        case .previewed:
            _ = try await previewed(flow)
            try await interrupt(interruption)
        case .authenticating:
            _ = try await previewed(flow)
            app.script.duringAuthentication = {
                do { try await self.interrupt(interruption) } catch { XCTFail("\(error)") }
            }
            await flow.restore()
            app.script.duringAuthentication = nil
        case .readingAgain:
            _ = try await previewed(flow)
            let hold = app.hold(.scanZone), restoring = Task { await flow.restore() }
            await hold.reached()
            try await interrupt(interruption)
            await hold.release()
            await restoring.value
        }
    }

    /// This Mac has the library's credentials by then. The one consent holds as long as the flow, and after it the system asks
    /// again, unless the Found is in CloudKit.
    func testAStopWhileTheNewLibraryIsFounded() async throws {
        let points: [(call: InMemorySyncTransport.Call, at: InMemorySyncTransport.Hold.Point, isFound: Bool)] = [
            (.createZone, .request, false), (.createZone, .reply, false), (.send, .request, false), (.send, .reply, true),
        ]
        for point in points {
            for interruption in Interruption.allCases {
                let name = "\(point), \(interruption.rawValue)"
                try await startOver()
                _ = try await library()
                let app = try await openApp(), flow = try begin()
                _ = try await previewed(flow)
                var hold: InMemorySyncTransport.Hold?
                app.prepare { _ in hold = app.hold(point.call, at: point.at) }
                let restoring = Task { await flow.restore() }
                try await until("it founds: \(name)") { hold != nil }
                await hold?.reached()
                XCTAssertEqual(flow.phase, .founding, name)
                XCTAssertEqual(try app.mac.credentials, [Self.one], name)
                let library = try app.mac.vault.syncBinding()?.libraryID
                try await interrupt(interruption)
                await hold?.release()
                await restoring.value
                try await goOn(after: interruption)

                var current = flow
                if let end = interruption.end {
                    XCTAssertEqual(flow.phase, .ended(end), name)
                    current = try begin()
                } else {
                    XCTAssertEqual(flow.failure, .failed(.stalePermit), name)
                }
                XCTAssertEqual(current.phase, .foundingStopped, name)
                await current.proceed()
                assertIsRestored(current, name)
                let asksAgain = interruption.end != nil && !point.isFound
                XCTAssertEqual(app.script.authenticationReasons, [Self.replacing] + (asksAgain ? [Self.founding] : []), name)
                let founded = try await assertItIsFounded(with: [Self.one], name)
                XCTAssertEqual(founded.rawValue, library, name)
            }
        }
    }

    private func grant(in flow: SyncRestoreFlow, line: UInt = #line) throws -> SyncSignatureGrant? {
        let field = try XCTUnwrap(Mirror(reflecting: flow).children.first { $0.label == "grant" }, line: line)
        XCTAssertTrue(type(of: field.value) == SyncSignatureGrant?.self, line: line)
        return field.value as? SyncSignatureGrant
    }

    /// The person can also say no to the founding, or CloudKit cannot be reached. It waits for them.
    func testAFoundingThatWaits() async throws {
        _ = try await library()
        let app = try await openApp(), first = try begin()
        _ = try await previewed(first)
        app.prepare { $0.failNext(.createZone, with: .networkUnavailable) }
        await first.restore()
        XCTAssertEqual(first.phase, .foundingStopped)
        XCTAssertEqual(first.failure, .failed(.networkUnavailable))
        XCTAssertEqual(try app.mac.credentials, [Self.one])
        let consent = try XCTUnwrap(grant(in: first))
        XCTAssertTrue(consent.isLive)
        first.close()
        XCTAssertFalse(consent.isLive)
        XCTAssertEqual(first.phase, .ended(.closed))
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        XCTAssertThrowsError(try app.devices.beginSyncPairing()) { XCTAssertEqual($0 as? SyncEnrollmentRefusal, .unfinished) }
        let flow = try begin()
        XCTAssertEqual(flow.phase, .foundingStopped)
        app.script.authenticationResults = [.cancelled, .failed]
        for failure in [nil, SyncRestoreFlow.Failure.notAuthenticated] {
            await flow.proceed()
            XCTAssertEqual(flow.phase, .foundingStopped)
            XCTAssertEqual(flow.failure, failure)
        }
        // Sync asks for nothing in the half minute after a lost connection.
        await flow.proceed()
        XCTAssertEqual(flow.phase, .foundingStopped)
        XCTAssertEqual(flow.failure, .failed(.networkUnavailable))
        app.mac.clock.advance(by: 30)
        await flow.proceed()
        assertIsRestored(flow)
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing] + Array(repeating: Self.founding, count: 3),
                       "the last consent holds for the next try")
        try await assertItIsFounded(with: [Self.one])
    }

    /// The library is founded in the account of the restore, so another one ends the flow that waits, also after a relaunch.
    func testAnotherAccountEndsAFoundingThatWaits() async throws {
        _ = try await library()
        let app = try await openApp(), first = try begin()
        _ = try await previewed(first)
        app.prepare { $0.failNext(.createZone, with: .networkUnavailable) }
        await first.restore()
        try await interrupt(.relaunch)
        try await goOn(after: .relaunch)
        let flow = try begin()
        try await interrupt(.gate)
        XCTAssertEqual(flow.phase, .foundingStopped)
        try await goOn(after: .gate)
        try await interrupt(.account)
        XCTAssertEqual(flow.phase, .ended(.accountChanged))
        XCTAssertNil(app.devices.syncRestore)
        try await goOn(after: .account)
        app.mac.clock.advance(by: 30)
        let next = try begin()
        await next.proceed()
        assertIsRestored(next)
        try await assertItIsFounded(with: [Self.one])
    }

    /// Something else gives the founding up while the flow waits, so there is nothing to go on with.
    func testAFoundingThatIsGivenUp() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        app.prepare { $0.failNext(.createZone, with: .networkUnavailable) }
        await flow.restore()
        XCTAssertEqual(flow.phase, .foundingStopped)
        let isGone = try await app.sync.endFounding()
        XCTAssertTrue(isGone)
        await flow.proceed()
        XCTAssertEqual(flow.phase, .ended(.closed))
        XCTAssertNil(app.devices.syncRestore)
        XCTAssertEqual(try app.mac.credentials, [Self.one])
        XCTAssertEqual(server.libraries, [Mac.libraryID])
    }

    /// Closed while the swap runs, before or after its commit: it goes on, and the founding is there for the next flow. Until it
    /// has ended there is no other one.
    func testClosingDuringTheSwap() async throws {
        for isCommitted in [false, true] {
            try await startOver()
            _ = try await library()
            let app = try await openApp(), flow = try begin(), keys = app.mac.library.keys
            nonisolated(unsafe) let vault = app.mac.vault
            _ = try await previewed(flow)
            @Sendable func close() {
                DispatchQueue.main.sync { MainActor.assumeIsolated {
                    XCTAssertEqual(flow.phase, .replacing)
                    XCTAssertFalse(flow.isCancellable)
                    flow.close()
                    XCTAssertEqual(flow.phase, .ended(.closed))
                    XCTAssertTrue(app.devices.syncRestore === flow, "no other one begins")
                } }
            }
            if !isCommitted {
                keys.afterDeviceSave = {
                    guard $0 == .syncAllowRemote else { return }
                    keys.afterDeviceSave = nil
                    close()
                }
            }
            // The one after the commit, and not that of the read authentication.
            let observer = NotificationCenter.default.addObserver(forName: .askKeyCredentialSnapshotDidChange, object: nil, queue: nil) { _ in
                if isCommitted, (try? vault.syncBinding())??.founder != nil { close() }
            }
            await flow.restore()
            NotificationCenter.default.removeObserver(observer)
            let name = "committed: \(isCommitted)"
            XCTAssertEqual(flow.phase, .ended(.closed), name)
            // The grant belongs to the flow only if the swap ends while it is still open.
            XCTAssertNil(try grant(in: flow), name)
            XCTAssertNil(flow.failure, name)
            XCTAssertNil(app.devices.syncRestore, name)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name)
            XCTAssertEqual(try app.mac.credentials, [Self.one], name)
            XCTAssertEqual(server.libraries, [Mac.libraryID], name)
            let next = try begin()
            XCTAssertEqual(next.phase, .foundingStopped, name)
            await next.proceed()
            assertIsRestored(next, name)
            XCTAssertEqual(app.script.authenticationReasons, [Self.replacing, Self.founding], name)
            try await assertItIsFounded(with: [Self.one], name)
        }
    }

    // MARK: The reader and the coordinator

    /// The gate has one listener, so there is never a coordinator beside the reader: nothing that asks for one gets it, and
    /// each is stopped before the next is made.
    func testNoCoordinatorBesideTheReader() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        let reader = try XCTUnwrap(app.sync.reader), events = app.log.events
        app.devices.screenDidUnlockOrWake()
        app.devices.managementWindowDidOpen()
        app.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
        await app.devices.devicesOpened()
        await assertThrows(SyncUnavailable(state: .noLibrary)) { try await app.sync.withCoordinator { _ in } }
        await settle(app)
        XCTAssertEqual(app.log.events, events)
        XCTAssertTrue(app.sync.reader === reader)
        XCTAssertNil(app.sync.running)
        await assertThrows(SyncUnavailable(state: .waiting(.unknown))) { try await app.sync.startReading() }
        await flow.restore()
        assertIsRestored(flow)
        try await assertItIsFounded(with: [Self.one])
        try assertOneAfterAnother()
        // The coordinator listens to the gate from now on.
        let cancels = app.log.count(.cancel)
        try await interrupt(.gate)
        XCTAssertGreaterThan(app.log.count(.cancel), cancels)
    }

    /// Something else founds a library meanwhile, and that one stands.
    func testALibraryThatBeginsBehindTheReader() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        let founding = try app.sync.newFounding(named: "R")
        let grant = try await app.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
        try await app.sync.found(founding, allowRemote: true, approvedBy: grant)
        XCTAssertNil(app.sync.reader)
        try assertOneAfterAnother()
        await flow.restore()
        XCTAssertNotNil(flow.failure)
        XCTAssertEqual(try app.mac.credentials, Self.mine)
        XCTAssertEqual(try app.mac.vault.syncBinding()?.libraryID, founding.libraryID.rawValue)
        flow.close()
        XCTAssertNotNil(app.sync.running)
        XCTAssertThrowsError(try begin()) { XCTAssertEqual($0 as? SyncEnrollmentRefusal, .inLibrary) }
    }

    /// A scan may go on after it was stopped. Until it has ended there is no coordinator.
    func testTheCoordinatorWaitsForTheReader() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        let hold = app.hold(.scanZone, ignoringCancel: true), restoring = Task { await flow.restore() }
        await hold.reached()
        let founding = try app.sync.newFounding(named: "R")
        let grant = try await app.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
        let beginning = Task { try await app.sync.found(founding, allowRemote: true, approvedBy: grant) }
        try await until("the library begins and the reader is stopped") { app.sync.reader == nil }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(app.sync.running)
        XCTAssertEqual(app.log.count(.made), 1)
        await hold.release()
        await restoring.value
        try await beginning.value
        XCTAssertNotNil(flow.failure)
        XCTAssertNotNil(app.sync.running)
        XCTAssertEqual(try app.mac.credentials, Self.mine)
        flow.close()
    }

    /// Whatever was made before had ended.
    private func assertOneAfterAnother(line: UInt = #line) throws {
        let events = app.log.events, made = events.indices.filter { events[$0] == .made }
        XCTAssertEqual(made.count, 2, line: line)
        for index in made.dropFirst() { XCTAssertEqual(events[index - 1], .cancel, line: line) }
    }

    // MARK: The management session

    /// Ten minutes after the person has done something last, the session ends as it does without a restore. What runs keeps it.
    func testTheManagementSessionIsNotKeptForNobody() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        func pass(_ intervals: Int) { for _ in 0..<intervals { flow.intervalPassed() } }
        func assertItIsKeptFor10(_ name: String, line: UInt = #line) {
            pass(9)
            XCTAssertTrue(SessionPolicy.isIdleExpiryHeld, name, line: line)
            pass(1)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name, line: line)
            pass(5)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name, line: line)
        }
        assertItIsKeptFor10("nobody types")
        XCTAssertTrue(flow.noteActivity())
        assertItIsKeptFor10("somebody has typed")

        var hold: InMemorySyncTransport.Hold?
        app.prepare { _ in hold = app.hold(.scanZone) }
        let finding = Task { await self.find(in: flow) }
        try await until("it reads") { hold != nil }
        await hold?.reached()
        pass(25)
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld, "it reads")
        await hold?.release()
        await finding.value
        assertItIsKeptFor10("nobody looks at the library")
        flow.showPreview()
        assertItIsKeptFor10("nobody looks at the preview")

        // The session has ended meanwhile, and the person comes back.
        app.mac.vault.endManagementSession()
        await flow.restore()
        XCTAssertEqual(flow.phase, .ended(.managementSessionEnded))
        XCTAssertFalse(flow.noteActivity())
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        XCTAssertEqual(app.script.authenticationReasons, [])
        try assertNothingIsReplaced()
    }

    // MARK: When none begins

    func testWhenARestoreIsRefused() async throws {
        let a = try await library(), app = try await openApp()
        func assertRefused(_ refusal: SyncEnrollmentRefusal, line: UInt = #line) {
            XCTAssertThrowsError(try begin(), line: line) { XCTAssertEqual($0 as? SyncEnrollmentRefusal, refusal, line: line) }
        }
        app.mac.vault.endManagementSession()
        assertRefused(.devices(.managementRequired))
        try app.mac.vault.beginManagementSession(using: .allow)

        let flow = try begin()
        assertRefused(.enrollmentOpen)
        XCTAssertThrowsError(try app.devices.beginSyncPairing()) { XCTAssertEqual($0 as? SyncEnrollmentRefusal, .enrollmentOpen) }
        flow.close()
        let pairing = try app.devices.beginSyncPairing()
        assertRefused(.enrollmentOpen)
        await pairing.cancel()
        try begin().close()

        app.mac.backend.accountState = .noAccount
        await app.devices.accountMayHaveChanged()
        let next = try begin()
        await find(in: next)
        XCTAssertEqual(next.phase, .key)
        XCTAssertEqual(next.failure, .refused(.devices(.accountUnavailable(.noAccount))))
        next.close()

        await a.coordinator.stop()
        let member = services(on: a)
        await member.launch()
        XCTAssertThrowsError(try member.devices.beginSyncRestore { "\($0) \($1)" }) { XCTAssertEqual($0 as? SyncEnrollmentRefusal, .inLibrary) }
    }
}
