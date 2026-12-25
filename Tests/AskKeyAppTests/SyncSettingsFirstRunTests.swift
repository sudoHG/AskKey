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

    /// The page itself scrolls to the group, once that has rows, or at once for a join that an earlier visit has read. Without
    /// the click it stays at its top.
    func testSettingsOpensAtTheGroup() async throws {
        for (joins, isLater) in [(false, false), (true, false), (true, true)] {
            let name = "joins: \(joins), later: \(isLater)"
            // Either way no sheet opens over a window that nobody sees: the button is off, or the join has begun.
            let other: SyncEnrollmentPairing?
            if isLater { try await beginWaiting(); other = nil } else { try await start(); other = try startOther() }
            defer { other?.finish() }
            DeviceServicesHost.install(b.devices)
            defer { DeviceServicesHost.install(nil) }
            let model = try XCTUnwrap(VaultViewModel.syncSettingsModel), (page, navigation) = try firstRun()
            let hasRead = { model.values(in: page.window).state != .undetermined }
            if isLater {
                page.window.hasManagementSession = true
                model.pageOpened(in: page.window)
                try await until("the earlier visit has read") { hasRead() }
                model.pageClosed()
                page.window.hasManagementSession = false
            }
            if joins { await model.joinFromFirstRun(in: page.window, navigation) } else { page.window.hasManagementSession = true }
            let (content, offscreen) = hosted(FrozenSettingsPage().environment(page.window))
            defer { offscreen.contentView = nil }
            try await until("the page has read") { hasRead() }
            await settle(b)
            content.layoutSubtreeIfNeeded()
            if joins {
                try await until("the page is at the group, \(name)") { Self.offset(of: content) > 300 }
                XCTAssertFalse(model.opensAtGroup)
            } else { XCTAssertEqual(Self.offset(of: content), 0, accuracy: 1) }
            XCTAssertNil(model.joinValues, name)
            model.pageClosed()
        }
    }

    /// A page that closes before the group had rows leaves nothing for the next visit.
    func testAnotherVisitStaysAtItsTop() async throws {
        try await start()
        let other = try startOther(), (page, navigation) = try firstRun()
        defer { other.finish() }
        await page.model.joinFromFirstRun(in: page.window, navigation)
        XCTAssertTrue(page.model.opensAtGroup)
        page.model.pageOpened(in: page.window)
        page.model.pageClosed()
        XCTAssertFalse(page.model.opensAtGroup)
    }

    /// A new Mac: nobody has opened its library, and the window is there before the device services. The click brings the
    /// group all the same.
    func testTheFirstLaunch() async throws {
        let c = services(on: try mac("C"))
        c.mac.vault.lock()
        await c.launch()
        // Another pairing keeps the button off, so no sheet opens over a window that nobody sees.
        try c.mac.vault.unlock()
        try c.mac.vault.beginManagementSession(using: .accepted)
        let other = try c.devices.beginSyncPairing()
        defer { other.finish() }
        c.mac.vault.lock()

        let page = try SyncTestPage(c), window = page.window
        pages.append(page)
        (window.isLocked, window.hasManagementSession, window.hasCompletedOnboarding, window.errorMessage) = (true, false, false, nil)
        XCTAssertEqual(window.onboardingCredentialCount, 0)
        let (content, offscreen) = hosted(SettingsView().environment(window))
        defer { offscreen.contentView = nil }
        func element(_ identifier: String) -> NSObject? {
            SyncSettingsRenderTests.withAccessibilityElements(of: content, in: offscreen) { elements in
                elements.first { SyncSettingsRenderTests.accessibility($0, "Identifier") as? String == identifier }
            }
        }
        XCTAssertNotNil(element("welcome-restore-backup"))
        XCTAssertNil(element("welcome-join-library"), "there are no device services")
        DeviceServicesHost.install(c.devices)
        defer { DeviceServicesHost.install(nil) }
        try await until("the services are there") { element("welcome-join-library") != nil }
        XCTAssertEqual(c.state, .undetermined)

        try XCTUnwrap(element("welcome-join-library")).perform(NSSelectorFromString("accessibilityPerformPress"))
        try await until("Settings has the group") { element("settings-sync-intro") != nil }
        XCTAssertEqual(c.state, .noLibrary)
        try await until("the page is at the group") { Self.offset(of: content) > 300 }
        XCTAssertNil(window.errorMessage)
        let model = try XCTUnwrap(VaultViewModel.syncSettingsModel)
        XCTAssertTrue(model.wantsToJoin)
        XCTAssertNil(model.joinValues)
        model.pageClosed()
    }

    /// `view` in a window that is never shown.
    private func hosted(_ view: some View) -> (NSView, NSWindow) {
        _ = NSApplication.shared
        let content = NSHostingView(rootView: view)
        content.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 500), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        return (content, window)
    }

    /// How far the page has scrolled.
    private static func offset(of content: NSView) -> CGFloat {
        content.layoutSubtreeIfNeeded()
        return scrollViews(in: content).map(\.documentVisibleRect.minY).max() ?? -1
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
