import XCTest

/// Required: the runner's real clicks on Settings → Devices. On macOS 26
/// Pair a Device… took no clicks while the Devices box held a single row;
/// the empty list row keeps a second row there (#299). A regression fails
/// these flows instead of only the optional screenshots (#301, #313).
final class DevicesE2ETests: E2EBaseCase {
    /// The runner's click on Pair a Device… opens the sheet, on every macOS release (#299).
    func testPairADeviceOpensItsSheet() throws {
        _ = openDevicesSettings(language: "en")
        click("settings-pair-device")
        XCTAssertTrue(app.windows["settings"].sheets.firstMatch.waitForExistence(timeout: 8), "Pair a Device… opened no sheet")
    }

    /// Pairing makes the iPhone an approver (#336): with exactly one paired
    /// iPhone, its row says it approves agent requests, and the runner's real
    /// clicks on **Remove** and its confirmation, the Mac's only way to stop
    /// an iPhone approving, take the row away (#299, #300).
    func testPairedIPhoneApprovesAgentRequestsUntilRemoved() throws {
        let page = openDevicesSettings(language: "en")
        pairSyntheticIPhone(page: page)
        showWhole(app.staticTexts["devices-row-reachability"].firstMatch, page: page)
        waitUntilShown("devices-row-approval", "Can approve agent requests.")
        clickInPage("devices-remove", page: page)
        clickInPage("devices-confirm-remove", page: page)
        let rename = app.buttons["devices-rename"].firstMatch
        let gone = NSPredicate { _, _ in !rename.exists }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 8), .completed,
                       "the removed iPhone is still listed")
        XCTAssertTrue(app.staticTexts["settings-devices-empty"].firstMatch.waitForExistence(timeout: 8), "No empty list row")
    }

    /// The runner adds another Mac to sync with real clicks and pastes, as a person does (#514). The other Mac lives in the App's
    /// process and does its part by itself (#509).
    func testAddAMacToSync() throws {
        let page = openDevicesSettings(language: "en", scenario: "screenshots-devices-sync")
        try addSyntheticMac(page: page)
        XCTAssertTrue(syntheticMac.waitForExistence(timeout: 8), "The added Mac is not in the group")
    }
}

extension E2EBaseCase {
    /// Settings on the E2E App's fake device services (#288), Pair a Device… in view.
    func openDevicesSettings(language: String, scenario: String = "screenshots-devices") -> XCUIElement {
        app.launchEnvironment["ASKKEY_E2E_SCENARIO"] = scenario
        app.launchEnvironment["ASKKEY_E2E_LANGUAGE"] = language
        app.launch()
        addTeardownBlock { [app] in app?.terminate() } // a hung query must not also hang the teardown
        moveManagementAboveDock()
        click("unlock-management")
        click("sidebar-settings")
        let page = app.scrollViews["settings-page"].firstMatch
        let pair = app.buttons["settings-pair-device"].firstMatch
        XCTAssertTrue(pair.waitForExistence(timeout: 8))
        for _ in 0..<6 where !pair.isHittable { page.scroll(byDeltaX: 0, deltaY: -300) }
        return page
    }

    /// Runs a fixture command of the device scenario and checks that it succeeded. The `timeout` is longer than what the
    /// command itself may take, which is 30 seconds for one of the second Mac's.
    func deviceFixture(_ command: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) throws {
        // Or a command that is sent again reads the report of the first time.
        try? FileManager.default.removeItem(at: runDirectory.appendingPathComponent("device-\(command).json"))
        try sendFixtureCommand(command)
        XCTAssertEqual(try waitForEvidence("device-\(command).json", timeout: timeout)["ok"] as? Bool, true, command, file: file, line: line)
    }

    /// Waits until the static text `identifier` shows `text`. Texts are found
    /// by identifier: after a field had focus, whole-window snapshots can
    /// hang on the cursor's remote element in CI.
    func waitUntilShown(_ identifier: String, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = app.staticTexts[identifier].firstMatch
        let shown = NSPredicate { _, _ in element.exists && (element.label.contains(text) || (element.value as? String)?.contains(text) == true) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shown, object: nil)], timeout: 8), .completed,
                       "Missing \(text)", file: file, line: line)
    }

    /// The runner clicks Pair a Device…; the fixture plays the iPhone scanning,
    /// revealing its code, the person typing it on the Mac and confirming on
    /// both, and the iPhone answering the delivery check. One iPhone is then listed.
    func pairSyntheticIPhone(page: XCUIElement) {
        click("settings-pair-device")
        XCTAssertTrue(app.descendants(matching: .any)["devices-pairing-qr"].waitForExistence(timeout: 8))
        XCTAssertNoThrow(try deviceFixture("phone-scan"))
        XCTAssertTrue(app.descendants(matching: .any)["devices-pairing-waiting"].waitForExistence(timeout: 8))
        XCTAssertNoThrow(try deviceFixture("phone-reveal"))
        XCTAssertTrue(app.textFields["devices-pairing-code"].waitForExistence(timeout: 8))
        XCTAssertNoThrow(try deviceFixture("phone-complete"))
        click("devices-pairing-done")
        XCTAssertNoThrow(try deviceFixture("phone-poll"))
        let rename = app.buttons["devices-rename"].firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 8))
        for _ in 0..<6 where !rename.isHittable { page.scroll(byDeltaX: 0, deltaY: -300) }
    }

    /// Scrolls down until the element and what little stands below it in its row are above the page's lower edge. The page goes
    /// on below the Devices box, so its end may show nothing of the box.
    func showWhole(_ element: XCUIElement, page: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), "Missing: \(element)", file: file, line: line)
        for _ in 0..<20 where element.frame.maxY + 48 > page.frame.maxY { page.scroll(byDeltaX: 0, deltaY: -60) }
    }

    /// The runner's real click on a Devices button, scrolled into view first.
    func clickInPage(_ identifier: String, page: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[identifier].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8), "Missing control: \(identifier)", file: file, line: line)
        for _ in 0..<6 where !button.isHittable { page.scroll(byDeltaX: 0, deltaY: -300) }
        XCTAssertTrue(button.isHittable, "Control is not visible: \(identifier)", file: file, line: line)
        button.click()
    }

    // MARK: Sync

    /// A command of the second Mac ends within 30 seconds, and says what it waited for if it fails.
    var syncTimeout: TimeInterval { 35 }

    /// The second Mac in the group.
    var syntheticMac: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "settings-sync-member").staticTexts
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Synthetic Mac", "Synthetic Mac")).firstMatch
    }

    /// From **Add a Mac to Sync…** to **Done**. The link and the other Mac's code go over the pasteboard.
    func addSyntheticMac(page: XCUIElement, whileLinkShows: () -> Void = {}, whileAsking: () -> Void = {}) throws {
        waitUntilEnabled("settings-sync-add") // on once the App knows that it is in no library
        clickInPage("settings-sync-add", page: page)
        XCTAssertTrue(app.buttons["sync-copy-link"].firstMatch.waitForExistence(timeout: 15), "No link")
        whileLinkShows()
        click("sync-copy-link")
        try deviceFixture("mac-join", timeout: syncTimeout)
        pasteIntoSheet("sync-code-entry")
        clickWhenEnabled("sync-confirm")
        XCTAssertTrue(app.buttons["sync-add"].firstMatch.waitForExistence(timeout: 8), "No consent")
        whileAsking()
        click("sync-add")
        try deviceFixture("mac-confirm", timeout: syncTimeout)
        click("sync-done")
        click("sync-later") // the offer of a recovery key, in the same sheet
    }

    /// Pastes what the other Mac has copied.
    func pasteIntoSheet(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields[identifier].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), "Missing field: \(identifier)", file: file, line: line)
        field.click()
        field.typeKey("v", modifierFlags: .command)
    }

    /// A button that is off until its field is filled in.
    func clickWhenEnabled(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        waitUntilEnabled(identifier, file: file, line: line)
        click(identifier, file: file, line: line)
    }

    func waitUntilEnabled(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[identifier].firstMatch
        let isEnabled = NSPredicate { _, _ in button.exists && button.isEnabled }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: isEnabled, object: nil)], timeout: 8), .completed,
                       "Still off: \(identifier)", file: file, line: line)
    }
}
