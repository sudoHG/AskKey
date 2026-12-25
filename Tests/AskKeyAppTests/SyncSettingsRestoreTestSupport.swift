import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// R restores A's library on the page that its person sees. Synthetic values only.
@MainActor
class SyncSettingsRestoreTestCase: SyncRestoreSwapTestCase {
    static let one = "SYNTHETIC-ONE = synthetic-value, ask"
    static let counts = SyncRestoreCounts(replaced: 1, added: 1)
    static let offline = SyncFailure.refused(.device(.iCloudUnavailable))

    private let previousLanguage = AppLanguage.current
    private var pages: [SyncTestPage] = []
    /// Where a backup goes that is made before a restore, how many were, and what the next ones fail with.
    let disk = BackupDiskRecorder()
    var exports = 0
    var exportError: (any Error)?

    override func tearDown() async throws {
        closePages()
        try await super.tearDown()
        AppLanguage.current = previousLanguage
    }

    override func startOver() async throws {
        closePages()
        try await super.startOver()
    }

    private func closePages() {
        for page in pages { page.model.pageClosed() }
        pages = []
    }

    /// A's library, with one credential.
    @discardableResult
    func library() async throws -> Mac {
        let a = try await restorable("A")[0]
        try a.create("SYNTHETIC-ONE")
        try await a.sync()
        return a
    }

    /// Opens R's page, and waits for its first read.
    func open(line: UInt = #line) async throws -> SyncTestPage {
        if app == nil { try await openApp() }
        let page = try SyncTestPage(app, backup: backup)
        pages.append(page)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
        return page
    }

    private var backup: BackupOperations {
        let vault = app.mac.vault, disk = disk
        return BackupOperations(
            export: { [weak self] in
                self?.exports += 1
                if let error = self?.exportError { throw error }
                return try vault.exportBackup(using: $0)
            }, plan: { _, _, _ in throw CancellationError() }, commit: { _, _ in throw CancellationError() },
            chooseExportDestination: { _ in disk.exportDestination }, chooseImportFile: { nil },
            write: { try disk.write($0, $1) }, read: { _ in throw CancellationError() })
    }

    // MARK: The person's steps

    /// The button, and the sheet asks for the key.
    func openSheet(_ page: SyncTestPage, line: UInt = #line) {
        page.model.actions.perform(.restore)
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .key(nil)), line: line)
    }

    /// The same, and the key opens the library.
    func openLibrary(_ page: SyncTestPage, line: UInt = #line) async throws {
        openSheet(page, line: line)
        page.restoring.open(written.groupedText)
        try await until("the library is there", line: line) { page.library != nil }
    }

    /// The same, and the person sees what a restore would do.
    func openPreview(_ page: SyncTestPage, line: UInt = #line) async throws {
        try await openLibrary(page, line: line)
        page.restoring.review()
        XCTAssertEqual(page.restore, SyncRestoreValues(stage: .preview(Self.counts, isChanged: false)), line: line)
    }

    /// The same, and the person has restored it. The sheet offers a new recovery key.
    func restore(_ page: SyncTestPage, line: UInt = #line) async throws {
        try await openPreview(page, line: line)
        page.restoring.restore()
        try await until("a new key is offered", line: line) { page.restore == Self.offer }
    }

    static let offer = SyncRestoreValues(stage: .recoveryKey(.offer))

    /// What the group says of a founding that waits for **Continue**.
    static func founding(_ stop: SyncStop? = nil) -> SyncBegun { SyncBegun(step: .founding(isRunning: false), stop: stop) }

    /// The transport that the services make next stops at its first call of this kind.
    func holdNext(_ call: InMemorySyncTransport.Call) -> () -> InMemorySyncTransport.Hold? {
        var hold: InMemorySyncTransport.Hold?
        app.prepare { [app] _ in hold = app!.hold(call) }
        return { hold }
    }
}

extension SyncTestPage {
    var restore: SyncRestoreValues? { model.restoreValues }
    var fork: SyncChooserSheet.Content? { model.restoreFork }
    /// The buttons as they were drawn with what the sheet shows now.
    var restoring: SyncRestoreActions { model.restoreActions }
    var library: SyncRestoreLibrary? { if case .library(let library)? = restore?.stage { library } else { nil } }
    var lists: [SyncListChoice] { if case .known(let lists)? = fork?.lists { lists } else { [] } }
    /// There is no sheet at all.
    var isWithoutSheet: Bool { restore == nil && fork == nil && model.restoreSheet == nil }
    /// The titles of the buttons in the last row that `SyncSettingsValues.library` brings and that are on.
    var beside: [String] {
        if case .start(_, let beside)? = rows.last { beside.filter(\.isEnabled).map(\.title) } else { [] }
    }
}
