import Foundation
import XCTest
@testable import AskKeyIntegrations

final class CopilotMCPDetectionTests: XCTestCase {
    func testDefaultSearchLocationsAreTheFixedLists() {
        let home = URL(fileURLWithPath: "/synthetic/home", isDirectory: true)
        let adapter = CopilotMCPAdapter(
            homeDirectory: home, helperURL: URL(fileURLWithPath: "/synthetic/askkey"),
            backupDirectory: URL(fileURLWithPath: "/synthetic/backups"), brokerSocketPath: "/synthetic/socket"
        )
        XCTAssertEqual(adapter.executableDirectories.map(\.path),
                       ["/synthetic/home/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        XCTAssertEqual(adapter.applicationDirectories.map(\.path), ["/Applications", "/synthetic/home/Applications"])
        XCTAssertEqual(adapter.configURL.path, "/synthetic/home/.copilot/mcp-config.json")
    }

    func testProcessEnvironmentIsFixedAndNeverFollowsCopilotHome() throws {
        let fixture = try CopilotMCPFixture()
        let environment = fixture.adapter().processEnvironment()
        XCTAssertEqual(Set(environment.keys), [
            "HOME", "PATH", "LANG", "LC_ALL", "NO_COLOR", "TERM", "COPILOT_OFFLINE", "ASKKEY_BROKER_SOCKET",
        ])
        XCTAssertEqual(environment["HOME"], fixture.home.path)
        XCTAssertEqual(environment["COPILOT_OFFLINE"], "true")
        XCTAssertEqual(environment["PATH"], "\(fixture.bin.path):/usr/bin:/bin:/usr/sbin:/sbin")
    }

    func testNothingInstalledIsNotInstalled() throws {
        let fixture = try CopilotMCPFixture(cli: false)
        XCTAssertThrowsError(try fixture.adapter().plan()) { XCTAssertEqual($0 as? CopilotMCPError, .notInstalled) }
        XCTAssertThrowsError(try fixture.adapter().connect()) { XCTAssertEqual($0 as? CopilotMCPError, .notInstalled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
    }

    func testCLIVersionOutputMustParseAtASupportedVersion() throws {
        XCTAssertEqual(CopilotMCPAdapter.cliVersion(in: CopilotCLISamples.bundledVersion), "1.0.122")
        XCTAssertEqual(CopilotMCPAdapter.cliVersion(in: CopilotCLISamples.updatedVersion), "1.0.130")
        for accepted in [CopilotCLISamples.bundledVersion, CopilotCLISamples.updatedVersion, "GitHub Copilot CLI 1.10.0.\n"] {
            let fixture = try CopilotMCPFixture()
            try fixture.set("version", accepted)
            XCTAssertEqual(try fixture.adapter().plan().installation.cliVersion,
                           CopilotMCPAdapter.cliVersion(in: accepted), accepted)
        }
        let rejected = [
            "GitHub Copilot CLI 1.0.121.\n", "GitHub Copilot CLI 0.0.400.\n", "GitHub Copilot CLI 2.0.0.\n",
            "GitHub Copilot CLI 1.0.123-0.\n", "1.0.122\n", "Copilot CLI 1.0.122.\n", "\nGitHub Copilot CLI 1.0.122.\n",
            "GitHub Copilot CLI 1.0.122..\n", "",
        ]
        for output in rejected {
            let fixture = try CopilotMCPFixture()
            try fixture.set("version", output)
            XCTAssertThrowsError(try fixture.adapter().connect(), output) {
                XCTAssertEqual($0 as? CopilotMCPError, .unsupportedVersion)
            }
            XCTAssertEqual(fixture.calls, ["--version"], output)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path), output)
        }
    }

    func testCLIWithoutJSONOutputIsUnsupportedEvenWithVSCode() throws {
        for mode in ["no-json", "fail"] {
            let fixture = try CopilotMCPFixture()
            try fixture.installVSCode(version: "1.146.0")
            try fixture.set("help-mode", mode)
            XCTAssertThrowsError(try fixture.adapter().connect(), mode) {
                XCTAssertEqual($0 as? CopilotMCPError, .unsupportedVersion)
            }
            XCTAssertFalse(fixture.calls.contains("mcp get askkey --json"), mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path), mode)
        }
    }

    func testPreflightTimeoutWritesNothing() throws {
        let fixture = try CopilotMCPFixture()
        try fixture.set("version-sleep", "")
        XCTAssertThrowsError(try fixture.adapter(timeout: 1).connect()) {
            XCTAssertEqual($0 as? CopilotMCPError, .timeout)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
    }

    func testVSCodeVersionComesFromItsInfoPlist() throws {
        let cases: [(String, Bool, String?)] = [
            ("1.146.0", false, "1.146.0"),
            ("1.143.0", false, "1.143.0"),
            ("1.148.0-insider", true, "1.148.0"),
            ("1.142.9", false, nil),
            ("2.0.0", false, nil),
            ("1.148.0-insider", false, nil),
            ("1.146", false, nil),
            ("latest", false, nil),
        ]
        for (reported, insiders, expected) in cases {
            let fixture = try CopilotMCPFixture(cli: false)
            try fixture.installVSCode(version: reported, insiders: insiders)
            if let expected {
                XCTAssertEqual(try fixture.adapter().plan().installation,
                               CopilotInstallation(cliVersion: nil, vscodeVersion: expected), reported)
            } else {
                XCTAssertThrowsError(try fixture.adapter().plan(), reported) {
                    XCTAssertEqual($0 as? CopilotMCPError, .unsupportedVersion)
                }
            }
        }
    }

    func testNewestSupportedVSCodeInEitherApplicationsFolderIsReported() throws {
        let fixture = try CopilotMCPFixture(cli: false)
        let userApplications = fixture.home.appendingPathComponent("Applications", isDirectory: true)
        try fixture.installVSCode(version: "1.140.0")
        try fixture.installVSCode(version: "1.147.0-insider", insiders: true, in: userApplications)
        var adapter = fixture.adapter()
        adapter = CopilotMCPAdapter(
            homeDirectory: adapter.homeDirectory, helperURL: adapter.helperURL,
            backupDirectory: adapter.backupDirectory, brokerSocketPath: adapter.brokerSocketPath,
            signing: .development, executableDirectories: [fixture.bin],
            applicationDirectories: [fixture.applications, userApplications]
        )
        XCTAssertEqual(try adapter.plan().installation.vscodeVersion, "1.147.0")

        let unreadable = try CopilotMCPFixture(cli: false)
        let contents = unreadable.applications.appendingPathComponent("Visual Studio Code.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertThrowsError(try unreadable.adapter().plan()) {
            XCTAssertEqual($0 as? CopilotMCPError, .unsupportedVersion)
        }
    }

    func testCLIAndVSCodeAreBothReported() throws {
        let fixture = try CopilotMCPFixture()
        try fixture.installVSCode(version: "1.146.0")
        try fixture.installVSCode(version: "1.100.0", insiders: true)
        XCTAssertEqual(try fixture.adapter().plan().installation,
                       CopilotInstallation(cliVersion: "1.0.122", vscodeVersion: "1.146.0"))
    }
}
