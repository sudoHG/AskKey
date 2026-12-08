import Darwin
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations

final class AntigravityMCPAdapterTests: AntigravityMCPTestCase {
    private typealias Failure = AntigravityMCPError

    func testMissingFileIsCreatedPrivatelyAndVerifiedThroughAgy() throws {
        let fixture = try AntigravityMCPFixture()
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        XCTAssertEqual(plan.state, .absent)
        XCTAssertEqual(plan.installation, .init(cliVersion: "1.5.25", apps: []))
        XCTAssertNil(fixture.configBytes, "Planning writes nothing")

        let status = try adapter.connect(plan)
        XCTAssertEqual(status, .init(connected: true, reason: "ok", installation: plan.installation,
                                     helperVersion: AskKeyVersion.current))
        XCTAssertEqual(fixture.config, "{\n  \"mcpServers\": {\n    \(fixture.expectedEntry(indent: "    "))\n  }\n}\n")
        XCTAssertEqual(fixture.mode(of: fixture.configURL), 0o600)
        XCTAssertEqual(fixture.mode(of: fixture.configURL.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(fixture.mode(of: fixture.home.appendingPathComponent(".gemini")), 0o700)
        XCTAssertEqual(fixture.agyCalls, ["--version", "mcp list --help", "--version", "mcp list --help", "mcp list"])
        XCTAssertEqual(fixture.agyMutations, [])
        XCTAssertEqual(fixture.lines("helper-calls"), ["mcp", "health"])
        let requests = fixture.lines("requests")
        XCTAssertEqual(requests.count, 2)
        let initialize = try JSONSerialization.jsonObject(with: Data(requests[0].utf8)) as? [String: Any]
        let clientInfo = (initialize?["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        XCTAssertEqual(clientInfo?["name"] as? String, "antigravity")
        XCTAssertEqual(try adapter.plan().state, .matching)
        XCTAssertTrue(try adapter.verify().connected)
    }

    func testExistingFileGetsOnlyTheOwnedMemberAndKeepsItsMode() throws {
        let fixture = try AntigravityMCPFixture()
        let before = """
        {
          "zeta": 1,
          "mcpServers": {
            "other": {"command": "/usr/bin/true", "env": {"TOKEN": "synthetic"}}
          },
          "alpha": [true]
        }

        """
        try fixture.writeConfig(before, mode: 0o644)
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        XCTAssertEqual(fixture.config, """
        {
          "zeta": 1,
          "mcpServers": {
            "other": {"command": "/usr/bin/true", "env": {"TOKEN": "synthetic"}},
            \(fixture.expectedEntry(indent: "    "))
          },
          "alpha": [true]
        }

        """)
        XCTAssertEqual(fixture.mode(of: fixture.configURL), 0o644)
        XCTAssertEqual(fixture.backupFiles, [], "The backup is deleted after a verified connection")
        XCTAssertEqual(fixture.agyMutations, [])

        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.config, before, "Removal restores every byte")
        XCTAssertEqual(fixture.mode(of: fixture.configURL), 0o644)
        XCTAssertEqual(fixture.backupFiles, [], "The backup is deleted after a verified removal")
        XCTAssertEqual(try adapter.plan().state, .absent)
    }

    func testCRLFFileWithoutServersKeepsItsLineEndings() throws {
        let fixture = try AntigravityMCPFixture()
        let before = "{\r\n\t\"theme\": \"dark\"\r\n}\r\n"
        try fixture.writeConfig(before)
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        let expected = "{\r\n\t\"theme\": \"dark\",\r\n\t\"mcpServers\": {\r\n\t\t\"askkey\": {\r\n\t\t\t\"command\": \""
            + fixture.helper.path + "\",\r\n\t\t\t\"args\": [\r\n\t\t\t\t\"mcp\"\r\n\t\t\t]\r\n\t\t}\r\n\t}\r\n}\r\n"
        XCTAssertEqual(fixture.config, expected)
        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.config, "{\r\n\t\"theme\": \"dark\",\r\n\t\"mcpServers\": {\r\n\t}\r\n}\r\n",
                       "Only Ask Key's member is removed; the container it needed stays")
    }

    func testMatchingEntryIsVerifiedWithoutWriting() throws {
        for extra in ["", ", \"disabled\": false"] {
            let fixture = try AntigravityMCPFixture()
            try fixture.writeConfig("{\"mcpServers\":{\"askkey\":{\"args\":[\"mcp\"],\"command\":\"\(fixture.helper.path)\"\(extra)}}}")
            let inode = fixture.inode(of: fixture.configURL)
            let adapter = fixture.adapter()
            let plan = try adapter.plan()
            XCTAssertEqual(plan.state, .matching)
            XCTAssertTrue(try adapter.connect(plan).connected)
            XCTAssertEqual(fixture.inode(of: fixture.configURL), inode, "The file was not replaced")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
            XCTAssertEqual(fixture.agyMutations, [])
        }
    }

    func testEditBetweenPlanAndConnectStopsWithoutWriting() throws {
        let fixture = try AntigravityMCPFixture()
        try fixture.writeConfig("{\"mcpServers\": {}}\n")
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        try fixture.writeConfig("{\"mcpServers\": {\"user\": {\"command\": \"/usr/bin/true\"}}}\n")
        XCTAssertEqual(failure { try adapter.connect(plan) }, .configurationChanged)
        XCTAssertEqual(fixture.config, "{\"mcpServers\": {\"user\": {\"command\": \"/usr/bin/true\"}}}\n")

        let missing = try AntigravityMCPFixture()
        let absentPlan = try missing.adapter().plan()
        try missing.writeConfig("{\"mcpServers\": {\"askkey\": {\"command\": \"/synthetic/other\"}}}\n")
        XCTAssertEqual(failure { try missing.adapter().connect(absentPlan) }, .configurationChanged)
        XCTAssertEqual(missing.config, "{\"mcpServers\": {\"askkey\": {\"command\": \"/synthetic/other\"}}}\n")
        XCTAssertTrue(missing.backupFiles.isEmpty)
    }

    func testClientMismatchRestoresTheOriginalFile() throws {
        let rows: [(String) -> String] = [
            { "askkey  stdio  disabled  \($0) mcp" },
            { "askkey  stdio  enabled   \($0) mcp extra" },
            { _ in "askkey  stdio  enabled   /synthetic/other-helper mcp" },
            { _ in "askkey  http   enabled   https://example.invalid/mcp" },
            { "askkey  stdio  enabled   \($0) mcp\naskkey  stdio  enabled   \($0) mcp" },
        ]
        for row in rows {
            let fixture = try AntigravityMCPFixture()
            let before = "{\n  \"mcpServers\": {\n    \"other\": {\"command\": \"/usr/bin/true\"}\n  }\n}\n"
            try fixture.writeConfig(before, mode: 0o640)
            try fixture.set("agy-mode", "list-file")
            try fixture.set("list-output", "NAME    TYPE   STATUS    COMMAND/URL\n" + row(fixture.helper.path) + "\n")
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed("client_mismatch"))
            XCTAssertEqual(fixture.config, before)
            XCTAssertEqual(fixture.mode(of: fixture.configURL), 0o640)
            XCTAssertEqual(fixture.backupFiles, [], "The backup is deleted after a successful rollback")
        }
        for mode in ["list-fail", "list-file"] {
            let fixture = try AntigravityMCPFixture()
            try fixture.set("agy-mode", mode)
            try fixture.set("list-output", "No MCP servers configured.\n")
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed("client_mismatch"))
            XCTAssertNil(fixture.configBytes, "A file Ask Key created is removed")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.configURL.deletingLastPathComponent().path), [])
        }
    }

    func testHelperAndBrokerFailuresStopBeforeWriting() throws {
        let cases: [(helperMode: String, signing: CodexHelperSigning, reason: String)] = [
            ("ok", CodexHelperSigning { _ in false }, "helper_signature"),
            ("malformed", .development, "helper_contract"),
            ("unhealthy", .development, "broker_unhealthy"),
        ]
        for (helperMode, signing, reason) in cases {
            let fixture = try AntigravityMCPFixture()
            try fixture.writeConfig("{}")
            let inode = fixture.inode(of: fixture.configURL)
            try fixture.set("helper-mode", helperMode)
            let adapter = fixture.adapter(signing: signing)
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed(reason))
            XCTAssertEqual(fixture.config, "{}")
            XCTAssertEqual(fixture.inode(of: fixture.configURL), inode, "The file was not replaced")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path), "No backup was taken")
            XCTAssertFalse(fixture.agyCalls.contains("mcp list"), "Nothing was written to verify")

            let missing = try AntigravityMCPFixture()
            try missing.set("helper-mode", helperMode)
            let fresh = missing.adapter(signing: signing)
            XCTAssertEqual(failure { try fresh.connect(fresh.plan()) }, .verificationFailed(reason))
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.home.appendingPathComponent(".gemini").path))
        }
    }

    func testTimedOutListingRollsBack() throws {
        let fixture = try AntigravityMCPFixture()
        try fixture.writeConfig("{}")
        try fixture.set("agy-mode", "list-sleep")
        let adapter = fixture.adapter(timeout: 1)
        XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .timeout)
        XCTAssertEqual(fixture.config, "{}")
        XCTAssertEqual(fixture.backupFiles, [])
    }

    func testRollbackConflictKeepsTheOtherWritersFileAndTheBackup() throws {
        let fixture = try AntigravityMCPFixture()
        try fixture.writeConfig("{\"mcpServers\": {}}")
        try fixture.set("agy-mode", "list-other-writer")
        let adapter = fixture.adapter()
        guard case .rollbackFailed(let original, let cleanup, let backup)? = failure({ try adapter.connect(adapter.plan()) }) else {
            return XCTFail("Expected a rollback failure")
        }
        XCTAssertEqual(original, .verificationFailed("client_mismatch"))
        XCTAssertEqual(cleanup, .restoreFailed)
        XCTAssertEqual(fixture.config, "{\"other-writer\": true}\n", "The other writer's file is left alone")
        XCTAssertEqual(try backup.map { try String(contentsOf: $0, encoding: .utf8) }, "{\"mcpServers\": {}}")
        XCTAssertEqual(fixture.backupFiles.map(\.lastPathComponent), backup.map { [$0.lastPathComponent] },
                       "Incomplete recovery keeps the backup")
    }

    func testVerifyReportsTheEntryWithoutWriting() throws {
        let fixture = try AntigravityMCPFixture()
        XCTAssertEqual(try fixture.adapter().verify().reason, "not_configured")
        try fixture.writeConfig("{\"mcpServers\": {\"askkey\": {\"command\": \"/synthetic/other\", \"args\": [\"mcp\"]}}}")
        XCTAssertEqual(try fixture.adapter().verify().reason, "configuration_conflict")
        try fixture.writeConfig("{\"mcpServers\": {\"askkey\": {\"command\": \"\(fixture.helper.path)\", \"args\": [\"mcp\"], \"disabled\": true}}}")
        XCTAssertEqual(try fixture.adapter().verify().reason, "configuration_disabled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
        XCTAssertEqual(fixture.lines("helper-calls"), [], "Without a matching entry the helper is not probed")
    }

    func testRemoveWithoutAnEntryOrAnyClientChangesNothing() throws {
        let fixture = try AntigravityMCPFixture(cli: false)
        XCTAssertFalse(try fixture.adapter().remove())
        XCTAssertNil(fixture.configBytes)
        try fixture.writeConfig("{\"mcpServers\": {\"askkey\": {\"command\": \"\(fixture.helper.path)\", \"args\": [\"mcp\"]}}}")
        XCTAssertTrue(try fixture.adapter().remove(), "Uninstall does not need Antigravity installed")
        XCTAssertEqual(fixture.config, "{\"mcpServers\": {}}")
        XCTAssertFalse(try fixture.adapter().remove())
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }
}
