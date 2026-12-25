import AskKeyTestSupport
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The page's own views over the model, never shown.
extension SyncSettingsViewModelTests {
    /// The sheet as the page has it, in a window as large as it wants to be.
    @MainActor
    final class Sheet {
        private let view: NSHostingView<SyncSheetContent>
        private let window: NSWindow

        init(_ model: SyncSettingsViewModel) {
            _ = NSApplication.shared
            view = NSHostingView(rootView: SyncSheetContent(model: model))
            window = NSWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
        }

        /// Once SwiftUI has drawn what changed.
        var size: CGSize {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            return view.fittingSize
        }

        /// Types into the only field.
        func type(_ text: String) throws {
            _ = size
            func fields(in view: NSView) -> [NSTextField] {
                view.subviews.flatMap { [$0 as? NSTextField].compactMap { $0 } + fields(in: $0) }.filter(\.isEditable)
            }
            let field = try XCTUnwrap(fields(in: view).first)
            XCTAssertTrue(window.makeFirstResponder(field))
            try XCTUnwrap(field.currentEditor() as? NSTextView).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            _ = size
        }

        var texts: [String] {
            _ = size
            return SyncSettingsRenderTests.withAccessibilityElements(of: view, in: window) { elements in
                elements.flatMap { element in
                    ["Label", "Value", "Identifier"].compactMap { SyncSettingsRenderTests.accessibility(element, $0) }.map { "\($0)" }
                }
            }
        }
    }

    private static let notAuthenticated = "System authentication didn't succeed; you can confirm again."

    /// While a sheet animates away it shows its last screen. A new key is not among those: its place stays empty.
    func testNoKeyStaysInASheetThatCloses() async throws {
        let (a, page) = try await openWithoutKey(), sheet = Sheet(page.model)
        a.script.authenticationResults = [.failed]
        page.model.perform(.createRecoveryKey)
        try await until("it says why") { if case .failed = page.stage { true } else { false } }
        XCTAssertTrue(sheet.texts.contains(Self.notAuthenticated))
        page.model.recoveryKeyActions.close()
        XCTAssertNil(page.stage)
        XCTAssertTrue(sheet.texts.contains(Self.notAuthenticated), "any other screen stays")

        page.model.perform(.createRecoveryKey)
        try await until("the key is shown") { page.newKey != nil }
        let key = try XCTUnwrap(page.newKey?.key.groupedText)
        XCTAssertTrue(sheet.texts.contains(key))
        let size = sheet.size
        page.model.recoveryKeyActions.close()
        XCTAssertNil(page.stage)
        let texts = sheet.texts
        XCTAssertFalse(texts.contains { $0.contains(key) })
        XCTAssertFalse(texts.contains(Self.notAuthenticated), "nor does it go back to an earlier screen")
        XCTAssertEqual(sheet.size, size)
    }

    /// A Remove goes on to the new key in the same sheet, and that one leaves nothing there either.
    func testARemoveGoesOnToTheKeyInItsSheet() async throws {
        let (_, page, others) = try await openLibrary(["C", "D"], keyOf: "D"), sheet = Sheet(page.model), title = "Remove “C”?"
        try await openRemove(page, others[0])
        XCTAssertTrue(sheet.texts.contains(title))
        answer(page, .replace)
        page.removing.remove()
        try await until("the key is shown") { page.newKey != nil }
        let key = try XCTUnwrap(page.newKey?.key.groupedText)
        XCTAssertTrue(sheet.texts.contains(key))
        XCTAssertFalse(sheet.texts.contains(title))
        page.model.recoveryKeyActions.close()
        XCTAssertFalse(sheet.texts.contains { $0.contains(key) })
    }

    /// A Mac that was removed. The button leads to the page's own dialog, and asks for nothing.
    func testEraseLocalDataOpensThePagesDialog() async throws {
        let (a, _) = try await pair(.member, others: ["C"]), window = try SyncTestPage(a).window, c = macs[1]
        DeviceServicesHost.install(a.devices)
        defer { DeviceServicesHost.install(nil) }
        let model = try XCTUnwrap(VaultViewModel.syncSettingsModel)
        let page = NSHostingView(rootView: FrozenSettingsPage().environment(window).frame(width: 760, height: 2_000))
        page.frame = CGRect(x: 0, y: 0, width: 760, height: 2_000)
        let offscreen = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: true)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = page
        page.layoutSubtreeIfNeeded()
        try await until("the page has read") { model.values(in: window).admissions.count == 2 }
        try await c.coordinator.refresh()
        try await c.remove(a.mac.admission)
        a.devices.screenDidUnlockOrWake()
        try await until("it is told") { model.values(in: window).state == .ended(.removed) }

        func asksForTheWord() -> Bool {
            SyncSettingsRenderTests.withAccessibilityElements(of: page, in: offscreen) { elements in
                elements.contains { SyncSettingsRenderTests.accessibility($0, "Value") as? String == FrozenEraseConfirmationPresentation.label }
            }
        }
        XCTAssertFalse(asksForTheWord())
        try SyncSettingsRenderTests.withAccessibilityElements(of: page, in: offscreen) { elements in
            let button = try XCTUnwrap(elements.first { SyncSettingsRenderTests.accessibility($0, "Identifier") as? String == "settings-sync-erase" })
            _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        XCTAssertTrue(asksForTheWord())
        XCTAssertEqual(a.prompts, 0)
        XCTAssertNotNil(try a.mac.vault.syncMembers().ownAdmission)
    }
}
