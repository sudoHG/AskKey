import AppKit
import AskKeyDevices
import AskKeyVault
import SwiftUI
import XCTest
@testable import AskKeyAppKit

/// **Join a Synced Library…** on the first-run page of B: Settings opens at the sync group, and the sheet by itself, once.
final class SyncSettingsFirstRunTests: SyncSettingsJoinTestCase {
    /// B's window as it is on the first-run page, or on the one of an empty library.
    private func firstRun(isFirst: Bool = true) throws -> (SyncTestPage, ManagementNavigation) {
        let page = try SyncTestPage(b)
        pages.append(page)
        (page.window.hasManagementSession, page.window.hasCompletedOnboarding) = (false, !isFirst)
        page.window.onboardingLaunchAtLoginEnabled = false
        return (page, ManagementNavigation())
    }

    /// The click, and Settings opens.
    private func click(_ page: SyncTestPage, _ navigation: ManagementNavigation, line: UInt = #line) async throws {
        await page.model.joinFromFirstRun(in: page.window, navigation)
        XCTAssertEqual(navigation.route, .settings, line: line)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
    }

    /// Another pairing, which keeps the group's button off until it is over.
    private func startOther() throws -> SyncEnrollmentPairing {
        try manage()
        return try b.devices.beginSyncPairing()
    }

    func testWhereItIsOffered() {
        for state in [SyncServicesState.undetermined, .noLibrary, .unfinished, .ended(.left), .ended(.removed), .ended(.reset), .ended(.notAdded)] {
            XCTAssertTrue(SyncSettingsViewModel.isOfferedAtFirstRun(in: state), "\(state)")
        }
        for state in [SyncServicesState.running(nil), .waiting(.noAccount), .waiting(.accountChanged), .storageUnavailable, .unreadable] {
            XCTAssertFalse(SyncSettingsViewModel.isOfferedAtFirstRun(in: state), "\(state)")
        }
    }

    func testTheSheetOpensOnce() async throws {
        for isFirst in [true, false] {
            let name = "onboarding: \(isFirst)"
            try await start()
            let (page, navigation) = try firstRun(isFirst: isFirst)
            page.answers = [.cancelled]
            await page.model.joinFromFirstRun(in: page.window, navigation)
            XCTAssertEqual(navigation.route, .library, "a cancelled authentication changes nothing: \(name)")
            XCTAssertEqual(page.window.hasCompletedOnboarding, !isFirst, name)
            XCTAssertFalse(page.window.hasManagementSession, name)
            XCTAssertNil(page.window.errorMessage, name)

            try await click(page, navigation)
            XCTAssertEqual(page.reasons.count, 2, name)
            XCTAssertEqual(page.window.settingsEntryState, .management, name)
            XCTAssertEqual(page.launches, isFirst ? [false] : [], "the page of an empty library has no switch: \(name)")
            try await until("the sheet is open: \(name)") { page.join == SyncJoinValues(stage: .link(nil)) }
            page.model.joinActions.cancel()
            await settle(b)
            XCTAssertNil(page.join, name)
            page.model.pageClosed()
            page.model.pageOpened(in: page.window)
            await settle(b)
            XCTAssertNil(page.join, "not at a later visit: \(name)")
        }
    }

    /// It waits for the button, as long as the page and the management session last.
    func testTheSheetWaitsForTheButton() async throws {
        let ends: [((SyncTestPage) -> Void)?] = [nil, { $0.model.pageClosed() }, { $0.window.hasManagementSession = false }]
        for (index, end) in ends.enumerated() {
            try await start()
            let other = try startOther(), (page, navigation) = try firstRun()
            try await click(page, navigation)
            try await until("the button is off: \(index)") { page.rows.last == .start(isEnabled: false) }
            XCTAssertNil(page.join, "\(index)")
            end?(page)
            await settle(b)
            page.window.hasManagementSession = true
            if end != nil { page.model.pageOpened(in: page.window) }
            other.finish()
            try await until("the button is on: \(index)") { page.rows.last == .start(isEnabled: true) }
            await settle(b)
            XCTAssertEqual(page.join, end == nil ? SyncJoinValues(stage: .link(nil)) : nil, "\(index)")
        }
    }

    /// The page itself scrolls to the group, once that has rows. Without the click it stays at its top.
    func testSettingsOpensAtTheGroup() async throws {
        for joins in [false, true] {
            try await start()
            // The button is off, so no sheet opens over a window that nobody sees.
            let other = try startOther()
            defer { other.finish() }
            DeviceServicesHost.install(b.devices)
            defer { DeviceServicesHost.install(nil) }
            let model = try XCTUnwrap(VaultViewModel.syncSettingsModel), (page, navigation) = try firstRun()
            if joins { await model.joinFromFirstRun(in: page.window, navigation) } else { page.window.hasManagementSession = true }
            let content = NSHostingView(rootView: FrozenSettingsPage().environment(page.window))
            content.sizingOptions = []
            // Never shown.
            let offscreen = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
            offscreen.isReleasedWhenClosed = false
            offscreen.contentView = content
            content.layoutSubtreeIfNeeded()
            try await until("the page has read") { model.values(in: page.window).state != .undetermined }
            await settle(b)
            content.layoutSubtreeIfNeeded()
            let scrolled = { Self.scrollViews(in: content).map(\.documentVisibleRect.minY).max() ?? -1 }
            if joins {
                try await until("the page is at the group") {
                    content.layoutSubtreeIfNeeded()
                    return scrolled() > 300
                }
            } else { XCTAssertEqual(scrolled(), 0, accuracy: 1) }
            XCTAssertNil(model.joinValues)
            model.pageClosed()
        }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
    }

    /// Its management session has ended, and the first-run page is the only way back. The group has the join, and no sheet opens
    /// over it, also not once it has been cancelled.
    func testAJoinThatHasBegun() async throws {
        try await beginWaiting()
        let (page, navigation) = try firstRun()
        XCTAssertTrue(page.model.isOfferedAtFirstRun)
        try await click(page, navigation)
        try await until("the group has it") { page.join(.waiting(.add)) }
        await settle(b)
        XCTAssertNil(page.join)
        await page.model.cancelBegun()
        try await until("another one can begin") { page.rows.last == .start(isEnabled: true) }
        await settle(b)
        XCTAssertNil(page.join)
    }
}
