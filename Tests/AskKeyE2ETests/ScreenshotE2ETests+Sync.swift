import XCTest

/// Sync in Settings → Devices (#514), with the second Mac of the `screenshots-devices-sync` scenario. A Mac is in one library at
/// a time, so the plan of the App that joins comes from a launch of its own.
extension ScreenshotE2ETests {
    func testAddingAMacInEnglish() throws { try captureAddingAMac(language: "en", tag: "en", firstNumber: 46) }
    func testAddingAMacInChinese() throws { try captureAddingAMac(language: "zh-Hans", tag: "zh", firstNumber: 50) }
    func testMergePlanInEnglish() throws { try captureMergePlan(language: "en", name: "49-en-sync-merge-plan") }
    func testMergePlanInChinese() throws { try captureMergePlan(language: "zh-Hans", name: "53-zh-sync-merge-plan") }

    /// The link, the consent and the group with both Macs.
    private func captureAddingAMac(language: String, tag: String, firstNumber: Int) throws {
        let page = openDevicesSettings(language: language, scenario: "screenshots-devices-sync")
        try addSyntheticMac(page: page, whileLinkShows: { captureSheet("\(firstNumber)-\(tag)-sync-link") },
                            whileAsking: { captureSheet("\(firstNumber + 1)-\(tag)-sync-consent") })
        XCTAssertTrue(syntheticMac.waitForExistence(timeout: 8), "The added Mac is not in the group")
        showWhole(app.descendants(matching: .any)["sync-allow-remote"].firstMatch, page: page) // the group's last row
        attachScreenshot(of: app.windows["settings"].firstMatch, "\(firstNumber + 2)-\(tag)-sync-macs")
    }

    private func captureMergePlan(language: String, name: String) throws {
        let page = openDevicesSettings(language: language, scenario: "screenshots-devices-sync")
        try deviceFixture("mac-offer", timeout: syncTimeout)
        waitUntilEnabled("settings-sync-join")
        clickInPage("settings-sync-join", page: page)
        pasteIntoSheet("sync-link-entry")
        clickWhenEnabled("sync-continue")
        try deviceFixture("mac-accept", timeout: syncTimeout)
        pasteIntoSheet("sync-code-entry")
        clickWhenEnabled("sync-confirm")
        try deviceFixture("mac-add", timeout: syncTimeout)
        XCTAssertTrue(app.buttons["sync-merge"].firstMatch.waitForExistence(timeout: 8), "No merge plan")
        captureSheet(name)
    }
}
