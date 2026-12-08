import Foundation
import XCTest
@testable import AskKeyIntegrations

final class AntigravityMCPDetectionTests: AntigravityMCPTestCase {
    private typealias Failure = AntigravityMCPError

    func testNothingInstalledIsNotInstalled() throws {
        let fixture = try AntigravityMCPFixture(cli: false)
        XCTAssertEqual(failure { try fixture.adapter().plan() }, .notInstalled)
        XCTAssertEqual(failure { try fixture.adapter().verify() }, .notInstalled)
    }

    func testDefaultLocationsStartWithTheInstallersBinDirectory() throws {
        let fixture = try AntigravityMCPFixture()
        // Only the locations are read here; nothing is detected or run.
        let defaults = AntigravityMCPAdapter(
            homeDirectory: fixture.home, helperURL: fixture.helper, backupDirectory: fixture.backups,
            brokerSocketPath: "", signing: .development
        )
        XCTAssertEqual(defaults.agyCandidates.map(\.path),
                       [fixture.agy.path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"])
        XCTAssertEqual(defaults.configURL, fixture.configURL)
        XCTAssertEqual(defaults.applicationDirectories.map(\.path),
                       ["/Applications", fixture.home.appendingPathComponent("Applications").path])
    }

    func testTheCLIIsResolvedOnEveryCall() throws {
        let fixture = try AntigravityMCPFixture(cli: false)
        try fixture.installApp("Antigravity.app", version: "2.38.0")
        let adapter = fixture.adapter()
        XCTAssertNil(try adapter.plan().installation.cliVersion)

        try fixture.installCLI()
        let plan = try adapter.plan()
        XCTAssertEqual(plan.installation.cliVersion, "1.5.25")
        XCTAssertTrue(try adapter.connect(plan).connected)
        XCTAssertEqual(fixture.agyCalls.last, "mcp list", "Verification used the CLI found in this call")
    }

    func testFakeCLIRejectsInheritedVariables() throws {
        let fixture = try AntigravityMCPFixture()
        // The seeded sentinels reach a child that inherits this process's environment.
        let process = Process()
        process.executableURL = fixture.agy
        process.arguments = ["--version"]
        process.currentDirectoryURL = fixture.home
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = fixture.home.path
        environment["PATH"] = "/usr/bin:/bin"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 93)
    }

    func testVersionOutputMustBeOnlyASupportedDottedVersion() throws {
        for output in ["1.5.25\n", "1.5.26", "1.5.100\n", "1.10.0\n"] {
            let fixture = try AntigravityMCPFixture()
            try fixture.set("version", output)
            XCTAssertEqual(try fixture.adapter().plan().installation.cliVersion,
                           output.trimmingCharacters(in: .newlines), output)
        }
        let rejected = ["1.5.24\n", "1.4.99\n", "0.9.9\n", "2.0.0\n", "agy 1.5.25\n", "v1.5.25\n",
                        "1.5.25 (Antigravity)\n", "1.5.25\n\n", " 1.5.25\n", "1.5.25\r\n", "1.5\n",
                        "1.5.25.1\n", "1.5.25-beta\n", "1..25\n", "1.5.٢\n", "", "\n"]
        for output in rejected {
            let fixture = try AntigravityMCPFixture()
            try fixture.set("version", output)
            XCTAssertEqual(failure { try fixture.adapter().plan() }, .unsupportedVersion, output)
            XCTAssertEqual(fixture.agyCalls, ["--version"], "No further command runs: \(output)")
        }
        let failing = try AntigravityMCPFixture()
        try failing.set("agy-mode", "version-fail")
        XCTAssertEqual(failure { try failing.adapter().plan() }, .unsupportedVersion)
    }

    func testListSubcommandMustBeAvailable() throws {
        let fixture = try AntigravityMCPFixture()
        try fixture.set("agy-mode", "no-list")
        XCTAssertEqual(failure { try fixture.adapter().plan() }, .unsupportedCLI)
        XCTAssertEqual(fixture.agyCalls, ["--version", "mcp list --help"])
        XCTAssertNil(fixture.configBytes)
    }

    func testAppAloneUsesItsBundleVersionAndHasNoClientCheck() throws {
        let fixture = try AntigravityMCPFixture(cli: false)
        try fixture.installApp("Antigravity.app", version: "2.38.0")
        try fixture.installApp("Antigravity IDE.app", version: "2.9.0")
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        XCTAssertEqual(plan.installation, .init(cliVersion: nil, apps: [
            .init(name: "Antigravity.app", version: "2.38.0"),
            .init(name: "Antigravity IDE.app", version: "2.9.0"),
        ]))
        let status = try adapter.connect(plan)
        XCTAssertTrue(status.connected)
        XCTAssertEqual(try adapter.plan().state, .matching)
        XCTAssertEqual(fixture.agyCalls, [])
        XCTAssertEqual(fixture.lines("helper-calls"), ["mcp", "health"])
    }

    func testAppBundlesInTheUsersApplicationsFolderCount() throws {
        let fixture = try AntigravityMCPFixture(cli: false)
        let personal = fixture.home.appendingPathComponent("Applications", isDirectory: true)
        try fixture.installApp("Antigravity IDE.app", version: "2.0.1", in: personal)
        let adapter = AntigravityMCPAdapter(
            homeDirectory: fixture.home, helperURL: fixture.helper, backupDirectory: fixture.backups,
            brokerSocketPath: "", signing: .development, agyCandidates: [fixture.agy],
            applicationDirectories: [fixture.applications, personal]
        )
        XCTAssertEqual(try adapter.plan().installation.apps, [.init(name: "Antigravity IDE.app", version: "2.0.1")])
    }

    func testUnsupportedOrUnreadableAppVersionsStopSetup() throws {
        let cases: [(name: String, version: String?)] = [
            ("Antigravity.app", "1.11.5"),
            ("Antigravity.app", "3.0.0"),
            ("Antigravity.app", "2.38"),
            ("Antigravity.app", "2.38.0 (1)"),
            ("Antigravity.app", nil),
            ("Antigravity IDE.app", "2.0.0"),
        ]
        for (name, version) in cases {
            let fixture = try AntigravityMCPFixture(cli: false)
            try fixture.installApp(name, version: version)
            XCTAssertEqual(failure { try fixture.adapter().plan() }, .unsupportedVersion, "\(name) \(version ?? "nil")")
            XCTAssertNil(fixture.configBytes)
        }
        let empty = try AntigravityMCPFixture(cli: false)
        try FileManager.default.createDirectory(at: empty.applications.appendingPathComponent("Antigravity.app"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(failure { try empty.adapter().plan() }, .unsupportedVersion, "A bundle without Info.plist")

        let mixed = try AntigravityMCPFixture(cli: false)
        try mixed.installApp("Antigravity.app", version: "1.11.5")
        try mixed.installApp("Antigravity IDE.app", version: "2.9.0")
        XCTAssertEqual(try mixed.adapter().plan().installation.apps, [.init(name: "Antigravity IDE.app", version: "2.9.0")])
    }

    func testTheCLIDecidesWhenItIsInstalled() throws {
        let fixture = try AntigravityMCPFixture()
        try fixture.installApp("Antigravity.app", version: "2.38.0")
        try fixture.installApp("Antigravity IDE.app", version: "1.0.0")
        XCTAssertEqual(try fixture.adapter().plan().installation,
                       .init(cliVersion: "1.5.25", apps: [.init(name: "Antigravity.app", version: "2.38.0")]))
        try fixture.set("version", "2.0.0\n")
        XCTAssertEqual(failure { try fixture.adapter().plan() }, .unsupportedVersion)
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }
}
