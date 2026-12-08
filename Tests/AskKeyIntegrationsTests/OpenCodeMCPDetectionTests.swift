import Foundation
import XCTest
@testable import AskKeyIntegrations

final class OpenCodeMCPDetectionTests: XCTestCase {
    func testVersionMustBeExactlyADottedSupportedVersion() throws {
        for accepted in ["1.19.6\n", "1.19.6", "1.19.10", "1.20.0\n", "1.100.0"] {
            let fixture = try OpenCodeMCPFixture()
            try fixture.set("version", accepted)
            XCTAssertEqual(try fixture.adapter().plan().version, accepted.trimmingCharacters(in: .newlines))
        }
        let rejected = [
            "1.19.5\n", "1.9.6\n", "2.0.0\n", "0.19.6\n", "1.19\n", "1.19.6.1\n", "v1.19.6\n", "1.19.6 \n",
            " 1.19.6\n", "1.19.6\n\n", "1.19.6\r\n", "1.19.6-beta\n", "\u{FF11}.19.6\n", "1.19.6\nupdate available\n",
            "1.19.6 \(OpenCodeMCPFixture.secret)\n", "", "1.0000000000.0\n",
        ]
        for version in rejected {
            let fixture = try OpenCodeMCPFixture()
            try fixture.set("version", version)
            XCTAssertThrowsError(try fixture.adapter().plan(), version) { error in
                XCTAssertEqual(error as? OpenCodeMCPError, .unsupportedVersion)
            }
        }
        let failing = try OpenCodeMCPFixture()
        try failing.set("mode", "version-fail")
        XCTAssertThrowsError(try failing.adapter().plan()) { error in
            XCTAssertEqual(error as? OpenCodeMCPError, .unsupportedVersion)
        }
        XCTAssertEqual(failing.calls, ["--version"])
        XCTAssertNil(failing.contents())
    }

    func testMissingExecutableIsNotInstalled() throws {
        let fixture = try OpenCodeMCPFixture(cli: false)
        let adapter = fixture.adapter()
        XCTAssertThrowsError(try adapter.plan()) { XCTAssertEqual($0 as? OpenCodeMCPError, .notInstalled) }
        XCTAssertThrowsError(try adapter.verify()) { XCTAssertEqual($0 as? OpenCodeMCPError, .notInstalled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configDirectory.path))
    }

    func testExecutableSearchTakesTheFirstExecutableCandidate() throws {
        let fixture = try OpenCodeMCPFixture()
        let local = fixture.home.appendingPathComponent(".local/bin/opencode")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.opencode, to: local)
        let installer = OpenCodeMCPAdapter(homeDirectory: fixture.home, helperURL: fixture.helper,
                                           backupDirectory: fixture.backups, brokerSocketPath: "/synthetic.sock")
        XCTAssertEqual(installer.opencodeExecutable, fixture.opencode, "~/.opencode/bin comes first")

        XCTAssertEqual(chmod(fixture.opencode.path, 0o644), 0)
        let fallback = OpenCodeMCPAdapter(homeDirectory: fixture.home, helperURL: fixture.helper,
                                          backupDirectory: fixture.backups, brokerSocketPath: "/synthetic.sock")
        XCTAssertEqual(fallback.opencodeExecutable, local, "A non-executable candidate is skipped")

        let missing = fixture.root.appendingPathComponent("missing/opencode")
        let explicit = OpenCodeMCPAdapter(homeDirectory: fixture.home, helperURL: fixture.helper,
                                          backupDirectory: fixture.backups, brokerSocketPath: "/synthetic.sock",
                                          opencodeCandidates: [missing, fixture.opencode, local])
        XCTAssertEqual(explicit.opencodeExecutable, local)
    }

    func testCandidatesAreLookedUpOnEveryCall() throws {
        let fixture = try OpenCodeMCPFixture(cli: false)
        let adapter = fixture.adapter()
        XCTAssertThrowsError(try adapter.plan()) { XCTAssertEqual($0 as? OpenCodeMCPError, .notInstalled) }
        try fixture.installCLI()
        XCTAssertEqual(try adapter.plan().version, "1.19.6", "An install after the adapter was made is seen")
        try FileManager.default.removeItem(at: fixture.opencode)
        XCTAssertThrowsError(try adapter.verify()) { XCTAssertEqual($0 as? OpenCodeMCPError, .notInstalled) }
    }

    func testChildPathStartsWithTheExecutablesDirectoryOnce() throws {
        let fixture = try OpenCodeMCPFixture()
        let adapter = fixture.adapter()
        let brew = URL(fileURLWithPath: "/opt/homebrew/bin/opencode")
        XCTAssertEqual(adapter.openCodeEnvironment(brew, home: fixture.home)["PATH"],
                       "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        XCTAssertEqual(adapter.openCodeEnvironment(fixture.opencode, home: fixture.home)["PATH"],
                       fixture.opencode.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }
}
