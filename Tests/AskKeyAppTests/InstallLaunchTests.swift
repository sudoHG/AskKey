import AskKeyBroker
import XCTest
@testable import AskKeyAppKit

@MainActor
final class InstallLaunchTests: AppLanguageExperienceTestSupport {
    func testOnlyRelocatedReleasesEnterInstallLaunch() {
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("Other.app", isDirectory: true)
        let info = ["CFBundleIdentifier": OfficialInstallTopology.productionBundleIdentifier]
        let development = OfficialInstallTopology.decide(bundleURL: bundle, isDevelopmentBuild: true)
        let release = OfficialInstallTopology.decide(bundleURL: bundle, isDevelopmentBuild: false)
        XCTAssertTrue(InstallLaunch.handles(release, info: info, authenticating: false))
        XCTAssertFalse(InstallLaunch.handles(development, info: info, authenticating: false))
        XCTAssertFalse(InstallLaunch.handles(release, info: info, authenticating: true))
        XCTAssertFalse(InstallLaunch.handles(.accepted(helperURL: bundle), info: info, authenticating: false))
        XCTAssertFalse(InstallLaunch.handles(.helperMismatch, info: info, authenticating: false))
        var local: [String: Any] = info
        local["AskKeyLocalTesting"] = true
        XCTAssertFalse(InstallLaunch.handles(release, info: local, authenticating: false))
    }

    func testLoginAndHelperLaunchesNeverInspectTheInstallation() async {
        var offers = 0
        await InstallLaunch.handle(AppLaunchSource(event: launchEvent(loginItem: true))) { offers += 1 }
        await InstallLaunch.handle(.helper) { offers += 1 }
        XCTAssertEqual(offers, 0)
        await InstallLaunch.handle(AppLaunchSource(event: launchEvent(loginItem: false))) { offers += 1 }
        XCTAssertEqual(offers, 1)
    }
}
