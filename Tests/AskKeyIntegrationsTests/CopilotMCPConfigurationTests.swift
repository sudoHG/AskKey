import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

/// File fixtures for `~/.copilot/mcp-config.json` and `settings.json`, run
/// without the CLI so that only the file rules decide (ADR 0016, Acceptance).
final class CopilotMCPConfigurationTests: XCTestCase {
    private func fixture() throws -> CopilotMCPFixture {
        let fixture = try CopilotMCPFixture(cli: false)
        try fixture.installVSCode(version: "1.146.0")
        return fixture
    }

    func testInsertionKeepsEveryOtherByteAndUninstallRestoresTheFile() throws {
        let originals = [
            // Comments, trailing commas, unknown keys, servers before other members.
            """
            {
              // Copilot servers
              "mcpServers": {
                "other": {"type": "local", "command": "/synthetic/other", "args": [],}, // keep
              },
              "unknown": {"nested": [1, 2.50, true, null]},
            }

            """,
            // Tabs, servers last, no trailing newline.
            "{\n\t\"future\": \"x\",\n\t\"mcpServers\": {\n\t\t\"other\": {\n\t\t\t\"url\": \"https://example.invalid\"\n\t\t}\n\t}\n}",
            // One line, an empty server list, a byte order mark.
            "\u{FEFF}{\"mcpServers\": {}, \"z\": 1}\n",
            // No server list yet.
            "{\n  \"theme\": \"synthetic\"\n}\n",
            "{}",
        ]
        // Without a server list, uninstall leaves the list Ask Key added, empty.
        let afterUninstall = [
            "{\n  \"theme\": \"synthetic\"\n}\n": "{\n  \"theme\": \"synthetic\",\n  \"mcpServers\": {\n  }\n}\n",
            "{}": "{\"mcpServers\": {}}",
        ]
        for original in originals {
            let fixture = try fixture()
            try fixture.writeConfig(original)
            XCTAssertTrue(try fixture.adapter().connect().connected, original)
            let written = try fixture.config()
            let document = try JSONCDocument(Data(written.utf8), syntax: .jsonc)
            XCTAssertEqual(document.value(at: ["mcpServers", "askkey"]), fixture.adapter().ownedMember, original)
            XCTAssertEqual(try fixture.adapter().plan().state, .matching, original)
            XCTAssertTrue(try fixture.adapter().uninstall(), original)
            // Raw bytes: reading a String would drop the byte order mark.
            XCTAssertEqual(try Data(contentsOf: fixture.configURL), Data((afterUninstall[original] ?? original).utf8),
                           original)
        }
    }

    func testInsertionFollowsCRLFLineEndingsAndIndentation() throws {
        let fixture = try fixture()
        let original = "{\r\n  \"mcpServers\": {\r\n    \"other\": {\r\n      \"command\": \"/bin/echo\"\r\n    }\r\n  }\r\n}\r\n"
        try fixture.writeConfig(original)
        XCTAssertTrue(try fixture.adapter().connect().connected)
        let helper = fixture.helper.path
        let expected = "{\r\n  \"mcpServers\": {\r\n    \"other\": {\r\n      \"command\": \"/bin/echo\"\r\n    },\r\n"
            + "    \"askkey\": {\r\n      \"tools\": [\r\n        \"*\"\r\n      ],\r\n      \"type\": \"local\",\r\n"
            + "      \"command\": \"\(helper)\",\r\n      \"args\": [\r\n        \"mcp\"\r\n      ]\r\n    }\r\n  }\r\n}\r\n"
        XCTAssertEqual(try fixture.config(), expected)
    }

    func testOwnedEntryIgnoresMemberOrderAndAcceptsEitherLocalType() throws {
        for type in ["local", "stdio"] {
            let fixture = try fixture()
            let text = """
                {"mcpServers": {"askkey": {"args": ["mcp"], "command": "\(fixture.helper.path)", "type": "\(type)", "tools": ["*"]}}}
                """
            try fixture.writeConfig(text)
            XCTAssertEqual(try fixture.adapter().plan().state, .matching, type)
            XCTAssertTrue(try fixture.adapter().connect().connected, type)
            XCTAssertEqual(try fixture.config(), text, "Nothing is rewritten")
        }
    }

    func testAnyOtherAskKeyEntryIsAConflictLeftUntouched() throws {
        let probe = try fixture()
        let helper = probe.helper.path
        let base = #""type": "local", "command": "\#(helper)", "args": ["mcp"], "tools": ["*"]"#
        let entries = [
            #"{\#(base), "env": {"TOKEN": "synthetic"}}"#,
            #"{\#(base), "env": {}}"#,
            #"{\#(base), "cwd": "/synthetic"}"#,
            #"{\#(base), "disabled": true}"#,
            #"{\#(base), "enabled": false}"#,
            #"{"type": "local", "command": "\#(helper)", "args": ["mcp"], "tools": ["list_credentials", "run"]}"#,
            #"{"type": "local", "command": "\#(helper)", "args": ["mcp"]}"#,
            #"{"command": "\#(helper)", "args": ["mcp"], "tools": ["*"]}"#,
            #"{"type": "local", "command": "/synthetic/other", "args": ["mcp"], "tools": ["*"]}"#,
            #"{"type": "local", "command": "\#(helper)", "args": ["mcp", "--debug"], "tools": ["*"]}"#,
            #"{"type": "local", "command": "\#(helper)", "args": "mcp", "tools": ["*"]}"#,
            #"{"type": "http", "url": "https://example.invalid/mcp", "tools": ["*"]}"#,
            #""askkey""#,
        ]
        for entry in entries {
            let fixture = try fixture()
            let text = #"{"mcpServers": {"askkey": \#(entry.replacingOccurrences(of: probe.helper.path, with: fixture.helper.path))}}"#
            try fixture.writeConfig(text)
            XCTAssertEqual(try fixture.adapter().plan().state, .different, entry)
            XCTAssertThrowsError(try fixture.adapter().connect(), entry) {
                XCTAssertEqual($0 as? CopilotMCPError, .conflictingEntry)
            }
            XCTAssertThrowsError(try fixture.adapter().uninstall(), entry) {
                XCTAssertEqual($0 as? CopilotMCPError, .conflictingEntry)
            }
            XCTAssertEqual(try fixture.config(), text, entry)
            XCTAssertEqual(fixture.helperCalls, [], entry)
        }
    }

    func testDisabledNameInSettingsIsAConflict() throws {
        for withEntry in [false, true] {
            let fixture = try fixture()
            if withEntry { try fixture.writeConfig(CopilotCLISamples.addedConfig(helper: fixture.helper.path)) }
            try fixture.writeSettings("{\n  // copilot mcp disable askkey\n  \"disabledMcpServers\": [\"other\", \"askkey\"],\n}\n")
            XCTAssertEqual(try fixture.adapter().plan().state, .disabled)
            XCTAssertThrowsError(try fixture.adapter().connect()) { XCTAssertEqual($0 as? CopilotMCPError, .disabledEntry) }
            XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.configURL.path), withEntry)
        }
        for settings in [#"{"disabledMcpServers": ["other"]}"#, #"{"disabledMcpServers": null}"#, #"{"theme": "dark"}"#] {
            let fixture = try fixture()
            try fixture.writeSettings(settings)
            XCTAssertEqual(try fixture.adapter().plan().state, .absent, settings)
        }
    }

    func testUnparseableFilesStopSetup() throws {
        let configs = ["", "{", "[]", #"{"mcpServers": []}"#, #"{"mcpServers": {"askkey": {}, "askkey": {}}}"#,
                       "{\"a\": 1} trailing", "{\"a\": \"\u{1}\"}"]
        for text in configs {
            let fixture = try fixture()
            try fixture.writeConfig(text)
            XCTAssertThrowsError(try fixture.adapter().connect(), text) {
                XCTAssertEqual($0 as? CopilotMCPError, .invalidConfiguration)
            }
            XCTAssertThrowsError(try fixture.adapter().uninstall(), text)
            XCTAssertEqual(try fixture.config(), text)
        }
        for settings in ["", "{", "[]", #"{"disabledMcpServers": "askkey"}"#, #"{"disabledMcpServers": [1]}"#] {
            let fixture = try fixture()
            try fixture.writeSettings(settings)
            XCTAssertThrowsError(try fixture.adapter().plan(), settings) {
                XCTAssertEqual($0 as? CopilotMCPError, .invalidConfiguration)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
        }
    }

    func testUnsafeFilesAndDirectoriesAreNeverWritten() throws {
        let symlink = try fixture()
        let target = symlink.root.appendingPathComponent("target.json")
        try Data("{\"mcpServers\": {}}".utf8).write(to: target)
        try FileManager.default.createDirectory(at: symlink.copilotDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlink.configURL, withDestinationURL: target)

        let hardLink = try fixture()
        try hardLink.writeConfig("{}")
        try FileManager.default.linkItem(at: hardLink.configURL, to: hardLink.root.appendingPathComponent("second.json"))

        let groupWritable = try fixture()
        try groupWritable.writeConfig("{}", mode: 0o664)

        let linkedDirectory = try fixture()
        let real = linkedDirectory.root.appendingPathComponent("real-copilot", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linkedDirectory.copilotDirectory, withDestinationURL: real)

        let sharedDirectory = try fixture()
        try sharedDirectory.writeConfig("{}")
        XCTAssertEqual(chmod(sharedDirectory.copilotDirectory.path, 0o775), 0)

        let linkedSettings = try fixture()
        try FileManager.default.createDirectory(at: linkedSettings.copilotDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedSettings.settingsURL, withDestinationURL: target)

        for (name, fixture) in [("symlink", symlink), ("hard link", hardLink), ("0664", groupWritable),
                                ("linked .copilot", linkedDirectory), ("0775 .copilot", sharedDirectory),
                                ("linked settings", linkedSettings)] {
            XCTAssertThrowsError(try fixture.adapter().connect(), name) {
                XCTAssertEqual($0 as? CopilotMCPError, .unsafeConfiguration, name)
            }
            XCTAssertEqual(fixture.helperCalls, [], name)
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "{\"mcpServers\": {}}")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])
        XCTAssertEqual(try groupWritable.config(), "{}")
    }
}
