import AppKit
import AskKeyBroker
import XCTest
@testable import AskKeyAppKit

@MainActor
final class InstallLaunchTests: AppLanguageExperienceTestSupport {
    private final class OtherCopy: NSRunningApplication, @unchecked Sendable {
        override var processIdentifier: pid_t { 123 }
        override var isTerminated: Bool { false }
        override var bundleURL: URL? { FileManager.default.temporaryDirectory.appendingPathComponent("Random/Ask Key.app") }
    }

    func testOpenMarksLaunchAndAcceptsAProcessAtAnotherPath() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Synthetic.app")
        var launches = 0
        try await InstallLaunch.open(url) { target, configuration in
            launches += 1
            XCTAssertEqual(target, url)
            XCTAssertEqual(configuration.arguments, ["--opened-by-installer"])
            XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
            XCTAssertTrue(configuration.promptsUserIfNeeded)
            return OtherCopy()
        }
        XCTAssertEqual(launches, 1)
    }

    func testRunningCopiesMatchByProductionIdentifierRegardlessOfPathAndExcludeSelf() {
        let process = OtherCopy()
        let applications: (String) -> [NSRunningApplication] = { id in
            XCTAssertEqual(id, OfficialInstallTopology.productionBundleIdentifier)
            return [process]
        }
        XCTAssertTrue(InstallLaunch.running(excluding: 123, applications: applications).isEmpty)
        let copies = InstallLaunch.running(excluding: 456, applications: applications)
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.first === process)
    }

    func testInstallerArgumentDoesNotChangeLaunchSourceOrAuthentication() {
        let arguments = ["AskKeyApp", "--opened-by-installer"]
        XCTAssertEqual(AppLaunchSource(event: nil, arguments: arguments), .active)
        XCTAssertEqual(AppLaunchSource(event: launchEvent(loginItem: true), arguments: arguments), .loginItem)
        XCTAssertEqual(AppLaunchSource(event: nil, arguments: arguments + [HelperHostApplication.backgroundLaunchArgument]), .helper)
        XCTAssertNil(ManagementAuthenticationSubprocess.parse(arguments: arguments))
    }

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
