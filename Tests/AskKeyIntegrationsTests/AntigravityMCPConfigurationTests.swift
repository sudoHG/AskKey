import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

/// File fixtures for `~/.gemini/config/mcp_config.json` (ADR 0016): every
/// entry that is not exactly Ask Key's, and every file that is not strict
/// JSON or not safe, is reported and left byte for byte as it was.
final class AntigravityMCPConfigurationTests: AntigravityMCPTestCase {
    private typealias Failure = AntigravityMCPError

    func testEntriesBeyondAskKeysAreConflictsLeftUntouched() throws {
        let fixture = try AntigravityMCPFixture()
        let helper = fixture.helper.path
        let entries = [
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"env\": {\"TOKEN\": \"synthetic\"}}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"env\": {}}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"cwd\": \"/tmp\"}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"disabledTools\": [\"run\"]}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\", \"--verbose\"]}",
            "{\"command\": \"\(helper)\", \"args\": []}",
            "{\"command\": \"\(helper)\"}",
            "{\"command\": \"/synthetic/other-helper\", \"args\": [\"mcp\"]}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"type\": \"stdio\"}",
            "{\"command\": \"\(helper)\", \"args\": [\"mcp\"], \"disabled\": \"true\"}",
            "{\"url\": \"https://example.invalid/mcp\"}",
            "\"\(helper) mcp\"",
            "null",
        ]
        for entry in entries {
            let text = "{\n  \"mcpServers\": {\n    \"askkey\": \(entry)\n  }\n}\n"
            try fixture.writeConfig(text)
            let adapter = fixture.adapter()
            let plan = try adapter.plan()
            XCTAssertEqual(plan.state, .different, entry)
            XCTAssertEqual(failure { try adapter.connect(plan) }, .conflictingEntry, entry)
            XCTAssertEqual(failure { try adapter.remove() }, .conflictingEntry, entry)
            XCTAssertEqual(fixture.config, text, entry)
        }
        XCTAssertTrue(fixture.backupFiles.isEmpty)
        XCTAssertEqual(fixture.agyMutations, [])
    }

    func testDisabledEntryIsReportedAndLeftUntouched() throws {
        let fixture = try AntigravityMCPFixture()
        for extra in ["", ", \"env\": {\"TOKEN\": \"synthetic\"}"] {
            let text = "{\"mcpServers\": {\"askkey\": {\"command\": \"\(fixture.helper.path)\", \"args\": [\"mcp\"], \"disabled\": true\(extra)}}}"
            try fixture.writeConfig(text)
            let adapter = fixture.adapter()
            let plan = try adapter.plan()
            XCTAssertEqual(plan.state, .disabled)
            XCTAssertEqual(failure { try adapter.connect(plan) }, .disabledEntry)
            XCTAssertEqual(failure { try adapter.remove() }, .disabledEntry)
            XCTAssertEqual(fixture.config, text)
        }
    }

    func testUnusualMemberOrderAndUnknownKeysAreKept() throws {
        let fixture = try AntigravityMCPFixture()
        let before = "{\"mcpServers\":{\"b\":{\"command\":\"/usr/bin/true\",\"futureField\":{\"x\":[1,2.5e3]}},\"a\":{\"url\":\"https://example.invalid\"}},\"$schema\":\"synthetic\"}"
        try fixture.writeConfig(before)
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        let entry = "\"askkey\": {\"command\": \"\(fixture.helper.path)\", \"args\": [\"mcp\"]}"
        XCTAssertEqual(fixture.config, before.replacingOccurrences(
            of: "\"https://example.invalid\"}}", with: "\"https://example.invalid\"}, \(entry)}"))
        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.config, before)
    }

    func testFilesThatAreNotStrictJSONStopSetup() throws {
        let fixture = try AntigravityMCPFixture()
        let files: [Data] = [
            "{\n  // agy refuses comments\n  \"mcpServers\": {}\n}\n",
            "{\"mcpServers\": {\"a\": {\"command\": \"/usr/bin/true\"},}}",
            "{\"mcpServers\": {\"askkey\": {\"command\": \"/a\"}, \"askkey\": {\"command\": \"/b\"}}}",
            "{\"mcpServers\": {}, \"mcpServers\": {}}",
            "[]",
            "{\"mcpServers\": []}",
            "{\"mcpServers\": null}",
            "",
            "{\"mcpServers\": {}",
        ].map { Data($0.utf8) } + [Data([0x7B, 0xFF, 0x7D])]
        for bytes in files {
            try fixture.writeConfig(bytes)
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.plan() }, .invalidConfiguration, String(decoding: bytes, as: UTF8.self))
            XCTAssertEqual(failure { try adapter.remove() }, .invalidConfiguration)
            XCTAssertEqual(failure { try adapter.verify() }, .invalidConfiguration)
            XCTAssertEqual(fixture.configBytes, bytes)
        }
        XCTAssertTrue(fixture.backupFiles.isEmpty)
        XCTAssertEqual(fixture.agyMutations, [])
    }

    func testUnsafeFilesAndDirectoriesStopSetup() throws {
        // A symbolic link to an otherwise valid file.
        let linked = try AntigravityMCPFixture()
        let target = linked.root.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createDirectory(at: linked.configURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.configURL, withDestinationURL: target)
        XCTAssertEqual(failure { try linked.adapter().plan() }, .unsafeConfiguration)
        XCTAssertEqual(failure { try linked.adapter().remove() }, .unsafeConfiguration)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "{}")

        // Writable by group or others, or reachable through a second link.
        for mode in [0o664, 0o606] as [mode_t] {
            let fixture = try AntigravityMCPFixture()
            try fixture.writeConfig("{}", mode: mode)
            XCTAssertEqual(failure { try fixture.adapter().plan() }, .unsafeConfiguration)
            XCTAssertEqual(fixture.config, "{}")
        }
        let hardLinked = try AntigravityMCPFixture()
        try hardLinked.writeConfig("{}")
        try FileManager.default.linkItem(at: hardLinked.configURL, to: hardLinked.root.appendingPathComponent("second"))
        XCTAssertEqual(failure { try hardLinked.adapter().plan() }, .unsafeConfiguration)

        // A symbolic link among the directories, or a parent others can write.
        let linkedDirectory = try AntigravityMCPFixture()
        let real = linkedDirectory.root.appendingPathComponent("real-gemini", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedDirectory.home.appendingPathComponent(".gemini"),
                                                   withDestinationURL: real)
        XCTAssertEqual(failure { try linkedDirectory.adapter().plan() }, .unsafeConfiguration)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])

        let openDirectory = try AntigravityMCPFixture()
        try openDirectory.writeConfig("{}")
        XCTAssertEqual(chmod(openDirectory.configURL.deletingLastPathComponent().path, 0o777), 0)
        XCTAssertEqual(failure { try openDirectory.adapter().plan() }, .unsafeConfiguration)
        XCTAssertEqual(openDirectory.config, "{}")
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }
}
