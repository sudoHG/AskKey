import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

private extension SyncTestPage {
    var oldLibrary: [String]? { values.library?.oldLibrary }
    /// Those buttons of its row that are on.
    var oldLibraryButtons: [String] {
        rows.flatMap(\.libraryButtons).filter { [.keepOldLibrary, .deleteOldLibrary].contains($0.action) && $0.isEnabled }.map(\.title)
    }
}

/// The group's offer to delete the library that a restore came from.
extension SyncSettingsRestoreTests {
    private static func deletion(_ failure: SyncFailure? = nil) -> SyncQuestion {
        SyncQuestion(subject: .oldLibrary, isRunning: failure == nil, failure: failure)
    }

    /// R has restored A's library, and its person wants no recovery key.
    private func offered(line: UInt = #line) async throws -> SyncTestPage {
        try await library()
        let page = try await open(line: line)
        try await restore(page, line: line)
        page.restoring.recoveryKey.later()
        try await until("the old library can go", line: line) { page.oldLibrary == ["A"] && page.isWithoutSheet }
        await settle(app)
        return page
    }

    private func assertItIsDeleted(_ page: SyncTestPage, _ name: String = "", line: UInt = #line) async throws {
        try await until("it is gone: \(name)", line: line) { page.oldLibrary == nil && page.question == nil }
        XCTAssertEqual(server.libraries.map(\.rawValue), [try app.mac.vault.syncBinding()?.libraryID], name, line: line)
        XCTAssertEqual(try app.mac.credentials, [Self.one], name, line: line)
        XCTAssertNil(page.window.errorMessage, name, line: line)
    }

    func testDeletingTheOldLibrary() async throws {
        let page = try await offered(), app = app!
        XCTAssertEqual(page.oldLibraryButtons, ["Keep", "Delete"])
        app.script.authenticationResults = [.cancelled, .failed]
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.model.perform(.deleteOldLibrary)
            page.model.perform(.deleteOldLibrary)
            XCTAssertEqual(page.question, Self.deletion())
            try await until("it says why") { page.question == Self.deletion(failure) }
            XCTAssertEqual(page.oldLibraryButtons, ["Keep", "Delete"])
        }
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing, Self.deleting, Self.deleting], "one press, one prompt")

        let hold = app.hold(.deleteZone)
        page.model.perform(.deleteOldLibrary)
        page.model.perform(.deleteOldLibrary)
        await hold.reached()
        XCTAssertEqual(page.question, Self.deletion())
        XCTAssertEqual(page.oldLibraryButtons, [])
        page.model.perform(.keepOldLibrary)
        page.model.perform(.leave)
        page.model.perform(.createRecoveryKey)
        page.model.restoreFromICloud()
        XCTAssertEqual(page.question, Self.deletion(), "one thing at a time")
        XCTAssertNil(page.stage)
        XCTAssertNil(page.window.errorMessage)
        await hold.release()
        try await assertItIsDeleted(page)
        XCTAssertEqual(app.log.count(.deleteZone), 1)
        XCTAssertEqual(app.prompts, 4)
        page.model.perform(.deleteOldLibrary)
        XCTAssertNil(page.question)
    }

    /// Nobody knows whether it is gone, or CloudKit did not take it. It stays offered, and the same button tries again.
    func testADeleteWithoutAnAnswer() async throws {
        let page = try await offered(), app = app!
        for (error, failure) in [(SyncTransportError.networkUnavailable, Self.offline), (.other, .other)] {
            app.mac.transport.failNext(.deleteZone, with: error)
            page.model.perform(.deleteOldLibrary)
            try await until("it says why: \(error)") { page.question == Self.deletion(failure) }
            await settle(app)
            XCTAssertEqual(page.oldLibrary, ["A"], "\(error)")
            XCTAssertEqual(server.libraries.count, 2, "\(error)")
            app.mac.clock.advance(by: 3_600)
        }
        // The deletion got through, but its reply did not.
        app.mac.transport.failNext(.deleteZone, with: .timedOut, after: 1)
        page.model.perform(.deleteOldLibrary)
        try await assertItIsDeleted(page)
        XCTAssertEqual(app.log.count(.deleteZone), 3)
    }

    /// Any other question or sheet takes the place of what the group says about it.
    func testSomethingElseAfterAFailure() async throws {
        let page = try await offered()
        app.script.authenticationResults = [.failed]
        page.model.perform(.deleteOldLibrary)
        try await until("it says why") { page.question == Self.deletion(.authenticationFailed) }
        page.model.perform(.leave)
        XCTAssertEqual(page.question?.subject, .leave(.asked))
        page.model.perform(.cancel)
        XCTAssertNil(page.question)
        XCTAssertEqual(page.oldLibrary, ["A"])
    }

    func testKeepingTheOldLibrary() async throws {
        let page = try await offered()
        page.model.perform(.keepOldLibrary)
        page.model.perform(.keepOldLibrary)
        try await until("it is not offered any more") { page.values.library?.oldLibrary == nil && app.status != nil }
        await settle(app)
        XCTAssertNil(page.oldLibrary)
        XCTAssertNil(page.question)
        XCTAssertNil(page.window.errorMessage)
        XCTAssertEqual(server.libraries.count, 2)
        XCTAssertEqual(app.log.count(.deleteZone), 0)
        XCTAssertEqual(app.prompts, 1, "nobody is asked for it")
        page.model.perform(.keepOldLibrary)
        await settle(app)
        XCTAssertNil(page.window.errorMessage)
    }

    /// The page closes or the management session ends. Before the person is authenticated nothing is deleted, and after it the
    /// deletion goes on. A failure is no news at the next visit, because the offer is still there.
    func testADeleteWithoutThePage() async throws {
        enum Step: CaseIterable { case prompt, deleting, failing, failed }
        for step in Step.allCases {
            for closesPage in [true, false] {
                let name = "\(step), page: \(closesPage)"
                try await startOver()
                let page = try await offered(), app = app!
                func leave() { if closesPage { page.model.pageClosed() } else { page.window.hasManagementSession = false } }
                func comeBack() {
                    page.window.hasManagementSession = true
                    page.model.pageOpened(in: page.window)
                }
                switch step {
                case .prompt:
                    var isClosed = false
                    app.script.authenticationResults = [.cancelled]
                    app.script.duringAuthentication = {
                        leave()
                        for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                        isClosed = Task.isCancelled
                    }
                    page.model.perform(.deleteOldLibrary)
                    try await until("the prompt is closed: \(name)") { isClosed }
                case .deleting, .failing:
                    let hold = app.hold(.deleteZone, at: .request)
                    if step == .failing { app.mac.transport.failNext(.deleteZone, with: .networkUnavailable) }
                    page.model.perform(.deleteOldLibrary)
                    if step == .deleting {
                        await hold.reached()
                        leave()
                        await settle(app)
                        comeBack()
                        XCTAssertEqual(page.question, Self.deletion(), "it goes on: \(name)")
                        leave()
                        await hold.release()
                    } else {
                        await hold.release()
                        leave()
                        try await until("it has failed: \(name)") { page.model.oldLibraryQuestion?.isRunning != true }
                    }
                case .failed:
                    app.script.authenticationResults = [.failed]
                    page.model.perform(.deleteOldLibrary)
                    try await until("it says why: \(name)") { page.question == Self.deletion(.authenticationFailed) }
                    leave()
                }
                await settle(app)
                comeBack()
                if step == .deleting {
                    try await assertItIsDeleted(page, name)
                } else {
                    XCTAssertNil(page.question, name)
                    XCTAssertEqual(page.oldLibrary, ["A"], name)
                    XCTAssertEqual(page.oldLibraryButtons, ["Keep", "Delete"], name)
                    XCTAssertEqual(server.libraries.count, 2, name)
                    XCTAssertNil(page.window.errorMessage, name)
                }
            }
        }
    }

    func testTheVaultsSessionEndsBeforeTheDelete() async throws {
        let page = try await offered()
        app.mac.vault.endManagementSession()
        page.model.perform(.deleteOldLibrary)
        XCTAssertFalse(page.window.hasManagementSession, "the page locks")
        await settle(app)
        XCTAssertNil(page.question)
        XCTAssertEqual(app.prompts, 1)
        XCTAssertEqual(app.log.count(.deleteZone), 0)
    }

    func testTheDeleteQuestionStaysWhileTheAccountIsUnavailable() async throws {
        let page = try await offered(), app = app!, prompts = app.prompts
        let (stream, gate) = AsyncStream.makeStream(of: Void.self)
        defer {
            gate.finish()
            app.script.duringAuthentication = nil
            app.mac.openGate()
            app.devices.updateSync()
        }
        app.script.duringAuthentication = { for await _ in stream { break } }
        page.model.perform(.deleteOldLibrary)
        try await until("the system asks") { app.prompts == prompts + 1 }
        try await interrupt(.gate)
        try await until("sync is waiting") { app.sync.state == .waiting(.unknown) }
        XCTAssertEqual(page.question, Self.deletion(), "the answer has not returned")
        gate.finish()
        try await until("the delete call returns") { page.question == nil }
        XCTAssertEqual(server.libraries.count, 2, "the closed gate did not delete the old library")
    }

    /// The old library has something that did not come, so nobody is asked to delete it.
    func testNothingIsOfferedAfterAnIncompleteRestore() async throws {
        let a = try await library()
        try a.create("SYNTHETIC-LOST")
        try await a.sync()
        let lost = try await onServer(a.item("SYNTHETIC-LOST"), for: a)
        insert(try await a.head(100, listing: [try XCTUnwrap(lost).listing]))
        server.deleteRecord(named: try name(a, "SYNTHETIC-LOST").text, in: Mac.libraryID)
        let page = try await open()
        try await openLibrary(page)
        page.restoring.review()
        XCTAssertEqual(page.restore?.stage, .preview(SyncRestoreCounts(replaced: 1, added: 1, missing: 1)))
        page.restoring.restore()
        try await until("a new key is offered") { page.restore == Self.offer }
        page.restoring.recoveryKey.later()
        try await until("the sheet closes") { page.isWithoutSheet }
        try await assertItIsFounded(with: [Self.one])
        await settle(app)
        XCTAssertNil(page.oldLibrary)
        XCTAssertEqual(page.oldLibraryButtons, [])
        page.model.perform(.deleteOldLibrary)
        XCTAssertNil(page.question)
    }
}
