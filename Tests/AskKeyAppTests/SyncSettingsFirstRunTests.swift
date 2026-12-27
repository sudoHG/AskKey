import AppKit
import AskKeyDevices
import AskKeyVault
import SwiftUI
import XCTest
@testable import AskKeyAppKit

/// **Join a Synced Library…** and **Restore from iCloud…** on the first-run page of B: Settings opens at the sync group, and the
/// sheet by itself, once.
final class SyncSettingsFirstRunTests: SyncSettingsJoinTestCase {
    /// What the person has clicked.
    @MainActor
    private enum Wish: CaseIterable {
        case join, restore

        var link: String {
            switch self {
            case .join: "welcome-join-library"
            case .restore: "welcome-restore-icloud"
            }
        }

        func click(_ page: SyncTestPage, _ navigation: ManagementNavigation) async {
            switch self {
            case .join: await page.model.joinFromFirstRun(in: page.window, navigation)
            case .restore: await page.model.restoreFromFirstRun(in: page.window, navigation)
            }
        }

        /// Its sheet is open, and no other.
        func isOpen(_ page: SyncTestPage) -> Bool {
            page.join == (self == .join ? SyncJoinValues(stage: .link(nil)) : nil)
                && page.restore == (self == .restore ? SyncRestoreValues(stage: .key(nil)) : nil)
        }

        func cancel(_ page: SyncTestPage) { if self == .join { page.model.joinActions.cancel() } else { page.restoring.cancel() } }
    }

    /// B's window as it is on the first-run page, or on the one of an empty library.
    private func firstRun(isFirst: Bool = true) throws -> (SyncTestPage, ManagementNavigation) {
        let page = try SyncTestPage(b)
        pages.append(page)
        (page.window.hasManagementSession, page.window.hasCompletedOnboarding) = (false, !isFirst)
        page.window.onboardingLaunchAtLoginEnabled = false
        return (page, ManagementNavigation())
    }

    /// The click, and Settings opens.
    private func click(_ wish: Wish = .join, _ page: SyncTestPage, _ navigation: ManagementNavigation, line: UInt = #line) async throws {
        await wish.click(page, navigation)
        XCTAssertEqual(navigation.route, .settings, line: line)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
    }

    private func hasNoSheet(_ page: SyncTestPage) -> Bool { page.join == nil && page.isWithoutSheet }

    /// Another pairing, which keeps the group's buttons off until it is over.
    private func startOther() throws -> SyncEnrollmentPairing {
        try manage()
        return try b.devices.beginSyncPairing()
    }

    func testWhereTheyAreOffered() {
        let ended = [SyncBindingPayload.State.left, .removed, .reset, .notAdded].map(SyncServicesState.ended)
        for state in [.undetermined, .noLibrary] + ended {
            XCTAssertTrue(SyncSettingsViewModel.isOfferedAtFirstRun(in: state), "\(state)")
            XCTAssertTrue(SyncSettingsViewModel.offersRestoreAtFirstRun(in: state), "\(state)")
        }
        for state in [SyncServicesState.running(nil), .waiting(.noAccount), .waiting(.accountChanged), .storageUnavailable, .unreadable] {
            XCTAssertFalse(SyncSettingsViewModel.isOfferedAtFirstRun(in: state), "\(state)")
            XCTAssertFalse(SyncSettingsViewModel.offersRestoreAtFirstRun(in: state), "\(state)")
        }
        // The join, or the founding, that has begun is there to go on with.
        XCTAssertTrue(SyncSettingsViewModel.isOfferedAtFirstRun(in: .unfinished))
        XCTAssertFalse(SyncSettingsViewModel.offersRestoreAtFirstRun(in: .unfinished))
    }

    func testTheSheetOpensOnce() async throws {
        for wish in Wish.allCases {
            for isFirst in [true, false] {
                let name = "\(wish), onboarding: \(isFirst)"
                try await start()
                let (page, navigation) = try firstRun(isFirst: isFirst)
                page.answers = [.cancelled]
                await wish.click(page, navigation)
                XCTAssertEqual(navigation.route, .library, "a cancelled authentication changes nothing: \(name)")
                XCTAssertEqual(page.window.hasCompletedOnboarding, !isFirst, name)
                XCTAssertFalse(page.window.hasManagementSession, name)
                XCTAssertNil(page.window.errorMessage, name)

                try await click(wish, page, navigation)
                XCTAssertEqual(page.reasons.count, 2, name)
                XCTAssertEqual(page.window.settingsEntryState, .management, name)
                XCTAssertEqual(page.launches, isFirst ? [false] : [], "the page of an empty library has no switch: \(name)")
                try await until("the sheet is open: \(name)") { wish.isOpen(page) }
                wish.cancel(page)
                await settle(b)
                XCTAssertTrue(hasNoSheet(page), name)
                page.model.pageClosed()
                page.model.pageOpened(in: page.window)
                await settle(b)
                XCTAssertTrue(hasNoSheet(page), "not at a later visit: \(name)")
            }
        }
    }

    /// It waits for the button, as long as the page and the management session last.
    func testTheSheetWaitsForTheButton() async throws {
        let ends: [((SyncTestPage) -> Void)?] = [nil, { $0.model.pageClosed() }, { $0.window.hasManagementSession = false }]
        for wish in Wish.allCases {
            for (index, end) in ends.enumerated() {
                let name = "\(wish), \(index)"
                try await start()
                let other = try startOther(), (page, navigation) = try firstRun()
                try await click(wish, page, navigation)
                try await until("the button is off: \(name)") { page.canStart == false }
                XCTAssertTrue(hasNoSheet(page), name)
                end?(page)
                await settle(b)
                page.window.hasManagementSession = true
                if end != nil { page.model.pageOpened(in: page.window) }
                other.finish()
                try await until("the button is on: \(name)") { page.canStart == true }
                await settle(b)
                XCTAssertTrue(end == nil ? wish.isOpen(page) : hasNoSheet(page), name)
            }
        }
    }

    func testAFirstRunWishEndsWhenThisMacIsAMember() async throws {
        for wish in Wish.allCases {
            try await startAsMembers()
            if wish == .restore {
                b.mac.vault.deviceAccess.invalidateAccount()
                b.devices.updateSync()
                try await until("the account is being checked") { if case .waiting = self.b.state { true } else { false } }
            }
            let (page, navigation) = try firstRun()
            try await click(wish, page, navigation)
            try await until("the wish ends") { !page.model.wantsToJoin && !page.model.wantsToRestore }
            try b.mac.vault.endSyncOnThisMac()
            b.sync.compare()
            try await until("this Mac has left") { page.values.state == .ended(.left) }
            XCTAssertTrue(hasNoSheet(page))
        }
    }

    /// The person comes back to the first-run page while the button is off, and clicks the other link.
    func testTheLastClickCounts() async throws {
        for (first, last) in [(Wish.join, Wish.restore), (.restore, .join)] {
            try await start()
            let other = try startOther(), (page, navigation) = try firstRun()
            try await click(first, page, navigation)
            try await until("the button is off: \(last)") { page.canStart == false }
            try await click(last, page, navigation)
            other.finish()
            try await until("its sheet is open: \(last)") { last.isOpen(page) }
            last.cancel(page)
            await settle(b)
            XCTAssertTrue(hasNoSheet(page), "\(last)")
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
        for (wish, name) in zip(Wish.allCases, ["C", "D"]) { try await launchAndClick(wish, on: name) }
    }

    private func launchAndClick(_ wish: Wish, on name: String) async throws {
        let c = services(on: try mac(name))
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
        for wish in Wish.allCases { XCTAssertNil(element(wish.link), "there are no device services") }
        DeviceServicesHost.install(c.devices)
        defer { DeviceServicesHost.install(nil) }
        try await until("the services are there") { Wish.allCases.allSatisfy { element($0.link) != nil } }
        XCTAssertEqual(c.state, .undetermined)

        try XCTUnwrap(element(wish.link)).perform(NSSelectorFromString("accessibilityPerformPress"))
        try await until("Settings has the group") { element("settings-sync-intro") != nil }
        XCTAssertEqual(c.state, .noLibrary)
        try await until("the page is at the group") { Self.offset(of: content) > 300 }
        XCTAssertNil(window.errorMessage)
        let model = try XCTUnwrap(VaultViewModel.syncSettingsModel)
        XCTAssertEqual(model.wantsToJoin, wish == .join)
        XCTAssertEqual(model.wantsToRestore, wish == .restore)
        XCTAssertNil(model.joinValues)
        XCTAssertNil(model.restoreSheet)
        model.pageClosed()
    }

    /// Under another account each try turns the services to `waiting` for a moment. The link stays, also when nobody has opened
    /// the page.
    func testAJoinUnderAnotherAccount() async throws {
        try await beginWaiting()
        let (page, _) = try firstRun()
        b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await b.devices.accountMayHaveChanged()
        do {
            try await b.sync.withCoordinator { _ in }
            XCTFail("sync runs under another account")
        } catch let error as SyncUnavailable { XCTAssertEqual(error.state, .waiting(.accountChanged)) }
        XCTAssertEqual(b.state, .waiting(.accountChanged))
        XCTAssertTrue(page.model.isOfferedAtFirstRun)
        XCTAssertFalse(page.model.offersRestoreAtFirstRun)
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
        XCTAssertFalse(page.model.offersRestoreAtFirstRun)
        for wish in Wish.allCases {
            // Before the services have started, both links are there.
            try await click(wish, page, navigation)
            try await until("the group has it") { page.join(.waiting(.add)) }
            await settle(b)
            XCTAssertTrue(hasNoSheet(page), "\(wish)")
        }
        await page.model.cancelBegun()
        try await until("another one can begin") { page.canStart == true }
        await settle(b)
        XCTAssertTrue(hasNoSheet(page))
    }
}
