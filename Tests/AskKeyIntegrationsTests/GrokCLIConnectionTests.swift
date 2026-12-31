import AskKeyBroker
import Darwin
import Foundation
import XCTest
@testable import AskKeyUnitTestSupport
@testable import AskKeyIntegrations

final class GrokCLIConnectionTests: GrokCLIAdapterTests {
    func testStatusRequiresListDoctorHelperAndBrokerTogether() throws {
        let fixture = try Fixture()
        let grok = try fixture.writeSupportedGrok()
        try fixture.startBroker()
        XCTAssertFalse(try fixture.adapter(grokExecutable: grok).status().connected)

        let connected = try fixture.adapter(grokExecutable: grok).connect()
        XCTAssertTrue(connected.connected, connected.reason)

        let text = try String(contentsOf: fixture.configURL, encoding: .utf8)
        XCTAssertFalse(text.contains("env ="))
        let customized = text + "tool_timeout_sec = 10\n"
        try Data(customized.utf8).write(to: fixture.configURL)
        XCTAssertTrue(try fixture.adapter(grokExecutable: grok).connect().connected)
        XCTAssertEqual(try String(contentsOf: fixture.configURL, encoding: .utf8), customized)
        fixture.stopBroker()
        let withoutBroker = try fixture.adapter(grokExecutable: grok).status()
        XCTAssertFalse(withoutBroker.connected)
        XCTAssertEqual(withoutBroker.reason, "broker_unhealthy")
    }
    func testAnotherCommandIsACommandMismatchAndAnUnmatchedEntryIsNotConfigured() throws {
        let fixture = try Fixture()
        let helper = fixture.helperURL.path
        let cases: [(String, String)] = [
            ("[mcp_servers.askkey]\ncommand = \"/usr/bin/true\"\nargs = [\"mcp\"]\nenabled = true\n", "command_mismatch"),
            ("[mcp_servers.askkey]\ncommand = '/usr/bin/true'\nargs = ['mcp']\n", "command_mismatch"),
            ("[mcp_servers.askkey]\nurl = \"https://mcp.example.invalid/askkey\"\n", "remote_connector"),
            // TOML literal strings are Ask Key's entry; without the CLI the check stops at `list`.
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\nargs = ['mcp']\n", "list_unavailable"),
            ("[mcp_servers.askkey]\ncommand = '\(helper)'\nargs = [\"mcp\"]\n", "list_unavailable"),
            // An explicit argument change conflicts with the approved invocation.
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\nargs = [\"serve\"]\n", "command_mismatch"),
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\n\"args\" = [\"mcp\"]\n", "command_mismatch"),
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\n", "command_mismatch"),
            // Ask Key's reader parses only a `[mcp_servers.askkey]` table with a command.
            ("[mcp_servers]\naskkey = { command = \"\(helper)\", args = [\"mcp\"] }\n", "not_configured"),
            ("[mcp_servers.askkey]\nenabled = true\n", "not_configured"),
        ]
        for (config, reason) in cases {
            try Data(config.utf8).write(to: fixture.configURL)
            let status = try fixture.adapter().status()
            XCTAssertFalse(status.connected, config)
            XCTAssertEqual(status.reason, reason, config)
            XCTAssertEqual(try String(contentsOf: fixture.configURL, encoding: .utf8), config)
        }
    }
    func testConnectionRejectsAnExecutableHelperThatFailsSignatureTrust() throws {
        let fixture = try Fixture()
        let grok = try fixture.writeSupportedGrok()
        try fixture.startBroker()
        let adapter = fixture.adapter(
            grokExecutable: grok,
            signing: CodexHelperSigning { _ in false }
        )

        XCTAssertThrowsError(try adapter.connect()) { error in
            XCTAssertEqual(error as? GrokCLIAdapterError, .verificationFailed("helper_signature"))
        }
    }
    func testMissingHelperSpawnKeepsENOENTAndRestoresOriginalTOML() throws {
        let fixture = try Fixture()
        try fixture.startBroker()
        let original = """
        # keep this comment
        [ui]
        simple_mode = true
        """
        try Data(original.utf8).write(to: fixture.configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fixture.configURL.path)

        let missing = fixture.directory.appendingPathComponent("no-such-helper")
        let grok = try fixture.writeExecutable(
            name: "grok-missing-helper",
            contents: """
            #!/bin/sh
            if [ "$1" = "mcp" ] && [ "$2" = "add" ] && [ "$3" = "--help" ]; then
              echo '--scope user'
              exit 0
            fi
            if [ "$1" = "mcp" ] && [ "$2" = "list" ]; then
              echo '[{"command":"\(missing.path)","args":["mcp"],"enabled":true,"name":"askkey","scope":"user"}]'
              exit 0
            fi
            if [ "$1" = "mcp" ] && [ "$2" = "doctor" ]; then
              echo '{"servers":[{"name":"askkey","transport":"stdio","target":"askkey mcp","healthy":true}]}'
              exit 0
            fi
            if [ "$1" = "mcp" ] && [ "$2" = "add" ]; then
              exit 0
            fi
            exit 1
            """
        )
        var adapter = fixture.adapter(grokExecutable: grok, signing: CodexHelperSigning { _ in true })
        adapter.helperExecutable = missing

        XCTAssertThrowsError(try adapter.connect()) { error in
            guard case GrokCLIAdapterError.verificationFailed(let reason) = error else {
                return XCTFail("expected verificationFailed with POSIX ENOENT, got \(error)")
            }
            let lowered = reason.lowercased()
            XCTAssertTrue(
                lowered.contains("no such file")
                    || lowered.contains("enoent")
                    || reason.contains("无此文件") // i18n-literal: Recognize the localized POSIX missing-file error.
                    || reason.contains("\(ENOENT)"),
                "spawn failure must keep the captured POSIX reason, got \(reason)"
            )
        }
        XCTAssertEqual(try String(contentsOf: fixture.configURL, encoding: .utf8), original)
        XCTAssertEqual(try fixture.posixMode(at: fixture.configURL), 0o640)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backupDataURL.path))
    }
}
