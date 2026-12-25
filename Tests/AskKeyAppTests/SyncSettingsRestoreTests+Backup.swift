import AppKit
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Export Backup…** over the preview, and the restore in the page's own view, never shown.
extension SyncSettingsRestoreTests {
    private static var preview: SyncRestoreValues { SyncRestoreValues(stage: .preview(counts)) }
    private static var failed: SyncRestoreValues { SyncRestoreValues(stage: .preview(counts), failure: .other) }

    /// The backup is there, with its own recovery key, in a sheet over the preview.
    private func openExport(_ page: SyncTestPage, line: UInt = #line) async throws -> BackupExportFlow {
        page.restoring.exportBackup()
        try await until("the backup is there", line: line) { page.model.restoreSheet?.export != nil }
        return try XCTUnwrap(page.model.restoreSheet?.export, line: line)
    }

    func testABackupFirst() async throws {
        try await library()
        let page = try await open(), app = app!
        try await openPreview(page)
        let flow = try XCTUnwrap(app.devices.syncRestore)
        for _ in 1..<SyncRestoreFlow.idleLimit { flow.intervalPassed() }
        page.duringPrompt = {
            flow.intervalPassed()
            XCTAssertTrue(SessionPolicy.isIdleExpiryHeld, "asking for a backup counts as activity")
            XCTAssertEqual(page.restore, SyncRestoreValues(stage: .preview(Self.counts), isAuthenticating: true))
            page.restoring.exportBackup()
            page.restoring.restore()
        }
        let shown = page.restoring
        shown.exportBackup()
        shown.exportBackup()
        try await until("the backup is there") { page.model.restoreSheet?.export != nil }
        page.duringPrompt = nil
        XCTAssertEqual(page.restore, Self.preview)
        XCTAssertEqual(page.reasons, [ManagementAuthenticationAction.exportBackup.reasonKey], "one press, one prompt")
        XCTAssertEqual(exports, 1)
        XCTAssertEqual(app.prompts, 0, "nothing is replaced yet")
        let export = try XCTUnwrap(page.model.restoreSheet?.export)
        page.restoring.exportBackup()
        shown.restore()
        await settle(app)
        XCTAssertTrue(page.model.restoreSheet?.export === export, "its sheet is open")
        XCTAssertEqual(app.prompts, 0)
        XCTAssertEqual(exports, 1)

        export.confirmation = try XCTUnwrap(export.recoveryKeyGroups.last)
        disk.exportDestination = FileManager.default.temporaryDirectory.appendingPathComponent("Synthetic.askkeybackup")
        XCTAssertTrue(export.save())
        XCTAssertEqual(disk.files.count, 1)
        page.model.closeExport()
        XCTAssertNil(page.model.restoreSheet?.export)
        XCTAssertEqual(page.restore, Self.preview, "the restore is as it was")

        // Another one, which the person cancels.
        let other = try await openExport(page)
        page.model.closeExport()
        XCTAssertNil(other.recoveryKey)
        XCTAssertEqual(page.restore, Self.preview)
        shown.restore()
        shown.restore()
        shown.exportBackup()
        try await until("a new key is offered") { page.restore == Self.offer }
        XCTAssertEqual(app.prompts, 1)
        XCTAssertEqual(page.reasons.count, 2, "no backup starts after Restore was pressed")
        XCTAssertEqual(try app.mac.credentials, [Self.one])
        XCTAssertEqual(disk.files.count, 1)
    }

    func testAnotherAccountDuringTheBackupPrompt() async throws {
        try await library()
        let page = try await open()
        try await openPreview(page)
        var cancelled = false
        page.duringPrompt = {
            do {
                try await self.interrupt(.account)
                try await self.until("the sheet closes") { page.isWithoutSheet }
            } catch { XCTFail("\(error)") }
            cancelled = Task.isCancelled
        }
        page.restoring.exportBackup()
        try await until("the prompt was cancelled") { cancelled }
        await settle(app)
        XCTAssertEqual(page.window.errorMessage, SyncFailure.stopped(.otherAccount).notice.text)
        XCTAssertEqual(exports, 0)
        try assertNothingIsReplaced()
    }

    /// The sheet says so itself, because the window's alert would wait below it. Whatever is pressed next takes that back.
    func testABackupThatFails() async throws {
        try await library()
        let page = try await open()
        try await openPreview(page)
        page.answers = [.cancelled, .failed]
        page.restoring.exportBackup()
        try await until("the prompt is closed") { page.reasons.count == 1 && page.restore == Self.preview }
        await settle(app)
        XCTAssertEqual(page.restore, Self.preview, "nobody has to be told")
        page.restoring.exportBackup()
        try await until("the authentication has failed") { page.restore == Self.failed }
        exportError = VaultError.databaseError("synthetic")
        page.duringPrompt = { XCTAssertNil(page.restore?.failure) }
        page.restoring.exportBackup()
        try await until("the export has failed") { self.exports == 1 && page.restore == Self.failed }
        page.duringPrompt = nil
        XCTAssertNil(page.window.errorMessage)
        XCTAssertNil(page.model.restoreSheet?.export)
        page.restoring.restore()
        XCTAssertNil(page.restore?.failure)
        try await until("a new key is offered") { page.restore == Self.offer }
    }

    /// The prompt closes with the sheet, and so does a backup that nobody has saved.
    func testTheBackupEndsWithItsSheet() async throws {
        let ends: [(SyncTestPage) -> Void] = [
            { $0.model.closeRestoreSheet() }, { $0.model.pageClosed() }, { $0.window.hasManagementSession = false },
        ]
        for (index, end) in ends.enumerated() {
            for isAsking in [true, false] {
                let name = "\(index), asking: \(isAsking)"
                try await startOver()
                try await library()
                let page = try await open()
                exports = 0
                try await openPreview(page)
                if isAsking {
                    var isClosed = false
                    page.duringPrompt = {
                        end(page)
                        for _ in 0..<200 where !Task.isCancelled { await Task.yield() }
                        isClosed = Task.isCancelled
                    }
                    page.restoring.exportBackup()
                    try await until("the prompt is closed: \(name)") { isClosed }
                    await settle(app)
                    XCTAssertEqual(exports, 0, name)
                } else {
                    let export = try await openExport(page)
                    XCTAssertNotNil(export.recoveryKey, name)
                    end(page)
                    try await until("its key is gone: \(name)") { export.recoveryKey == nil }
                    XCTAssertFalse(export.save(), name)
                }
                try await until("the sheet closes: \(name)") { page.isWithoutSheet }
                XCTAssertNil(page.window.errorMessage, name)
                try assertNothingIsReplaced(name)
            }
        }
    }

    // MARK: The view

    /// Only what the person types reaches the restore, and it goes through the sheets one after another in the same place.
    func testTheSheetInThePage() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        try a.create("SYNTHETIC-ONE")
        try await a.sync()
        _ = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let page = try await open()
        openSheet(page)
        let sheet = SyncSettingsViewModelTests.Sheet(page.model), flow = try XCTUnwrap(app.devices.syncRestore), key = written.groupedText
        XCTAssertTrue(sheet.texts.contains("backup-import-recovery-key"))
        XCTAssertEqual(flow.key, "")
        try sheet.type(key)
        XCTAssertEqual(flow.key, key)
        page.restoring.open(key)
        try await until("the lists are there") { page.fork != nil }
        XCTAssertTrue(sheet.texts.contains("sync-use-list"))
        XCTAssertTrue(sheet.texts.contains("sync-cancel"))
        XCTAssertFalse(sheet.texts.contains("sync-close"), "it ends the restore")
        XCTAssertEqual(flow.key, key, "the field is gone, and its text did not go to the restore")
        page.model.chooseRestoreList(page.lists[0])
        try await until("the library is there") { page.library != nil }
        page.restoring.review()
        XCTAssertTrue(sheet.texts.contains("sync-export-backup"))
        page.restoring.restore()
        try await until("a new key is offered") { page.restore == Self.offer }
        XCTAssertTrue(sheet.texts.contains("sync-create-key"))
        page.restoring.recoveryKey.create()
        try await until("the key is shown") { page.newKey != nil }
        let new = try XCTUnwrap(page.newKey?.key.groupedText)
        XCTAssertTrue(sheet.texts.contains(new))
        page.restoring.recoveryKey.close()
        try await until("the sheet closes") { page.isWithoutSheet }
        XCTAssertFalse(sheet.texts.contains { $0.contains(new) }, "nothing keeps a new key")
    }
}
