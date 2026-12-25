import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends the sheet of a restore, and what only stops a step of it (credential-sync spec → What ends a flow).
extension SyncSettingsRestoreTests {
    private enum Step: CaseIterable {
        case key, reading, library, preview, prompt, readingAgain, founding, stopped, offer

        /// This Mac has the library's credentials by then.
        var isReplaced: Bool {
            switch self {
            case .founding, .stopped, .offer: true
            case .key, .reading, .library, .preview, .prompt, .readingAgain: false
            }
        }
        /// Something runs, or has run in vain, and the sheet says why it came to nothing.
        var isTried: Bool {
            switch self {
            case .reading, .prompt, .readingAgain, .founding, .stopped: true
            case .key, .library, .preview, .offer: false
            }
        }
    }

    private enum Ending: CaseIterable { case page, window, session, account }

    /// `body` runs once the person has come so far, and then whatever waited there goes on.
    private func stop(_ page: SyncTestPage, at step: Step, by body: @escaping () async throws -> Void) async throws {
        var held: InMemorySyncTransport.Hold?
        switch step {
        case .key: openSheet(page)
        case .reading:
            openSheet(page)
            let hold = holdNext(.scanZone)
            page.restoring.open(written.groupedText)
            try await until("it reads") { hold() != nil }
            held = hold()
        case .library: try await openLibrary(page)
        case .preview: try await openPreview(page)
        case .prompt:
            try await openPreview(page)
            var hasRun = false
            app.script.duringAuthentication = {
                do { try await body() } catch { XCTFail("\(error)") }
                hasRun = true
            }
            page.restoring.restore()
            try await until("the system has asked") { hasRun }
            app.script.duringAuthentication = nil
            return await settle(app)
        case .readingAgain:
            try await openPreview(page)
            held = app.hold(.scanZone)
            page.restoring.restore()
        case .founding:
            try await openPreview(page)
            let hold = holdNext(.createZone)
            page.restoring.restore()
            try await until("it founds") { hold() != nil }
            held = hold()
        case .stopped:
            try await openPreview(page)
            app.prepare { $0.failNext(.createZone, with: .networkUnavailable) }
            page.restoring.restore()
            try await until("the founding has stopped") {
                page.restore == SyncRestoreValues(stage: .foundingStopped, failure: Self.offline)
            }
        case .offer: try await restore(page)
        }
        await held?.reached()
        try await body()
        await held?.release()
        await settle(app)
    }

    /// The group has the founding that a restore has left, and **Continue** goes on with it.
    private func goOnInTheGroup(_ page: SyncTestPage, _ name: String, line: UInt = #line) async throws {
        try await until("the group has it: \(name)", line: line) { page.values.begun?.step == .founding(isRunning: false) }
        XCTAssertEqual(page.beside, [], name, line: line)
        // Sync asks for nothing in the half minute after a lost connection.
        app.mac.clock.advance(by: 30)
        page.model.actions.continueAdd()
        try await until("this Mac is a member: \(name)", line: line) { app.isRunning && page.values.begun == nil }
        try await assertItIsFounded(with: [Self.one], name, line: line)
    }

    /// The page closes, the management session ends in the window or in the vault, or another account is signed in. Nothing is
    /// replaced by then, or the group has the rest.
    func testTheSheetEndsAtEachStage() async throws {
        for step in Step.allCases {
            // Nobody has asked for any account's libraries while the person types.
            for ending in Ending.allCases where !(step == .key && ending == .account) {
                let name = "\(step), \(ending)"
                try await startOver()
                try await library()
                let page = try await open(), app = app!
                try await stop(page, at: step) {
                    switch ending {
                    case .page: page.model.pageClosed()
                    case .window: page.window.hasManagementSession = false
                    case .session: try await self.interrupt(.lock)
                    case .account: try await self.interrupt(.account)
                    }
                }
                // Nothing of the restore runs any more, and only the next press asks the vault.
                if step == .offer, ending == .session { page.restoring.recoveryKey.create() }
                if step == .offer, ending == .account {
                    XCTAssertEqual(page.restore, Self.offer, "it is still this Mac's to make")
                    page.model.closeRestoreSheet()
                }
                try await until("the sheet closes: \(name)") { page.isWithoutSheet }
                XCTAssertNil(page.stage, name)
                XCTAssertNil(app.devices.syncRestore, name)
                XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name)
                let isTold = ending == .account && step != .offer
                XCTAssertEqual(page.window.errorMessage, isTold ? SyncFailure.stopped(.otherAccount).notice.text : nil, name)
                XCTAssertEqual(page.window.hasManagementSession, ending == .page || ending == .account, name)
                guard step.isReplaced else {
                    try assertNothingIsReplaced(name)
                    continue
                }
                XCTAssertEqual(try app.mac.credentials, [Self.one], name)
                if ending == .session { try await goOn(after: .lock) }
                if ending == .account { try await goOn(after: .account) }
                page.window.hasManagementSession = true
                page.model.pageOpened(in: page.window)
                await settle(app)
                XCTAssertTrue(page.isWithoutSheet, "nothing opens by itself: \(name)")
                if step == .offer {
                    try await until("the group offers it: \(name)") { page.keyRow?.buttons == ["Later", "Create…"] }
                } else {
                    try await goOnInTheGroup(page, name)
                }
            }
        }
    }

    /// The connection is gone for a moment. The sheet is back where it was, says why, and the same button tries again.
    func testAClosedGateAtEachStage() async throws {
        for step in Step.allCases where step != .offer {
            let name = "\(step)"
            try await startOver()
            try await library()
            let page = try await open()
            try await stop(page, at: step) { try await self.interrupt(.gate) }
            let stage: SyncRestoreValues.Stage
            switch step {
            case .key, .reading: stage = .key(nil)
            case .library: stage = .library(try XCTUnwrap(page.library, name))
            case .preview, .prompt, .readingAgain: stage = .preview(Self.counts)
            case .founding, .stopped, .offer: stage = .foundingStopped
            }
            let values = SyncRestoreValues(stage: stage, failure: step.isTried ? Self.offline : nil)
            try await until("it is back: \(name)") { page.restore == values }
            try await goOn(after: .gate)
            if step.isReplaced {
                page.restoring.close()
                XCTAssertTrue(page.isWithoutSheet, name)
                try await goOnInTheGroup(page, name)
                continue
            }
            if step == .key || step == .reading {
                page.restoring.open(written.groupedText)
                try await until("the library is there: \(name)") { page.library != nil }
            }
            if page.library != nil { page.restoring.review() }
            page.restoring.restore()
            try await until("it is restored: \(name)") { page.restore == Self.offer }
            try await assertItIsFounded(with: [Self.one], name)
        }
    }

    /// **Cancel** stops what runs, and goes back to where that began. Pressed twice it does not close the sheet as well.
    func testCancelStopsAStepFirst() async throws {
        try await library()
        let page = try await open(), app = app!
        openSheet(page)
        let hold = holdNext(.scanZone)
        page.restoring.open(written.groupedText)
        try await until("it reads") { hold() != nil }
        await hold()?.reached()
        let reading = page.restoring
        reading.cancel()
        reading.cancel()
        try await until("the key is there again") { page.restore == SyncRestoreValues(stage: .key(nil)) }
        reading.cancel()
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .key(nil)), "it was drawn for the step")
        await hold()?.release()
        XCTAssertEqual(app.devices.syncRestore?.key, written.groupedText)

        page.restoring.open(written.groupedText)
        try await until("the library is there") { page.library != nil }
        page.restoring.review()
        let preview = SyncRestoreValues(stage: .preview(Self.counts))
        app.script.duringAuthentication = {
            page.restoring.cancel()
            for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
            XCTAssertTrue(Task.isCancelled, "the system closes its prompt")
        }
        page.restoring.restore()
        try await until("the preview is there again") { app.prompts == 1 && page.restore == preview }
        app.script.duringAuthentication = nil
        let again = app.hold(.scanZone)
        page.restoring.restore()
        await again.reached()
        let checking = page.restoring
        checking.cancel()
        checking.cancel()
        try await until("the preview is there again") { page.restore == preview }
        await again.release()
        await settle(app)
        XCTAssertEqual(page.restore, preview)
        try assertNothingIsReplaced()

        page.restoring.cancel()
        XCTAssertTrue(page.isWithoutSheet)
        XCTAssertNil(app.devices.syncRestore)
        openSheet(page)
    }

    /// What is being replaced is replaced, also without the sheet. Until then no other restore begins, and then the window knows
    /// how many credentials there are, on whichever page it is.
    func testTheSheetClosesWhileItReplaces() async throws {
        for (endsSession, committed) in [(false, false), (true, false), (true, true)] {
            let name = "the session ends: \(endsSession), committed: \(committed)"
            try await startOver()
            let a = try await library()
            try a.create("SYNTHETIC-TWO")
            try await a.sync()
            let app = try await openApp(empty: endsSession), page = try await open(), keys = app.mac.library.keys
            page.window.refreshCredentialSummary()
            XCTAssertEqual(page.window.onboardingCredentialCount, endsSession ? 0 : 1, name)
            try await openLibrary(page)
            page.restoring.review()
            nonisolated(unsafe) let vault = app.mac.vault
            @Sendable func close() {
                // The key store still holds the vault's recursive lock on this thread.
                if endsSession { vault.endManagementSession() }
                DispatchQueue.main.sync { MainActor.assumeIsolated {
                    XCTAssertEqual(page.restore, SyncRestoreValues(stage: .replacing), name)
                    if endsSession { page.window.hasManagementSession = false } else { page.restoring.close() }
                    XCTAssertTrue(page.values.isPairing, "no other one begins: \(name)")
                    XCTAssertEqual(page.canStart, false, name)
                } }
            }
            if !committed {
                keys.afterDeviceSave = {
                    guard $0 == .syncAllowRemote else { return }
                    keys.afterDeviceSave = nil
                    close()
                }
            }
            let observer = NotificationCenter.default.addObserver(forName: .askKeyCredentialSnapshotDidChange, object: nil, queue: nil) { _ in
                if committed, (try? vault.syncBinding())??.founder != nil { close() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            page.restoring.restore()
            let replaced = !endsSession || committed
            try await until("it has ended: \(name)") {
                app.devices.syncRestore == nil && page.window.onboardingCredentialCount == (replaced ? 2 : 0)
            }
            XCTAssertTrue(page.isWithoutSheet, name)
            if endsSession { try vault.beginManagementSession(using: .allow) }
            XCTAssertEqual(try app.mac.credentials.count, replaced ? 2 : 0, name)
            XCTAssertEqual(server.libraries, [Mac.libraryID], name)
            page.window.hasManagementSession = true
            guard replaced else {
                XCTAssertNil(try vault.syncBinding(), name)
                continue
            }
            try await until("the group has it: \(name)") { page.values.begun == Self.founding() }
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// The vault's session can end before the window's. Whatever is pressed next locks the page, and does nothing else.
    func testTheVaultsSessionEndsUnderTheSheet() async throws {
        let presses: [(Step, (SyncTestPage) -> Void)] = [
            (.key, { $0.restoring.open(self.written.groupedText) }), (.library, { $0.restoring.review() }),
            (.preview, { $0.restoring.restore() }), (.preview, { $0.restoring.exportBackup() }),
        ]
        for (index, (step, press)) in presses.enumerated() {
            try await startOver()
            try await library()
            let page = try await open(), app = app!
            try await stop(page, at: step) { app.mac.vault.endManagementSession() }
            press(page)
            XCTAssertFalse(page.window.hasManagementSession, "\(index)")
            try await until("the sheet closes: \(index)") { page.isWithoutSheet }
            await settle(app)
            XCTAssertNil(app.devices.syncRestore, "\(index)")
            XCTAssertEqual(app.prompts, 0, "\(index)")
            XCTAssertEqual(page.reasons, [], "\(index)")
            XCTAssertNil(page.window.errorMessage, "\(index)")
            try assertNothingIsReplaced("\(index)")
        }
    }

    /// The same at a fork, whose choice changes nothing and still needs the session.
    func testTheVaultsSessionEndsAtAFork() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        _ = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let page = try await open()
        openSheet(page)
        page.restoring.open(written.groupedText)
        try await until("the lists are there") { page.fork != nil }
        app.mac.vault.endManagementSession()
        page.model.chooseRestoreList(page.lists[0])
        XCTAssertFalse(page.window.hasManagementSession)
        try await until("the sheet closes") { page.isWithoutSheet }
        try assertNothingIsReplaced()
    }
}
