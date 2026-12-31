import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

final class OpenCodeMCPConfigurationTests: XCTestCase {
    private typealias Failure = OpenCodeMCPError

    func testLegacyEntryBlocksPlanningRevalidationAndVerification() throws {
        let fixture = try OpenCodeMCPFixture()
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        try fixture.write(#"{"mcp":{"askkey":{"type":"local","command":["other"]}}}"#, to: "config.json")
        XCTAssertThrowsError(try adapter.plan()) { XCTAssertEqual($0 as? Failure, .conflictingEntry) }
        XCTAssertThrowsError(try adapter.connect(plan)) { XCTAssertEqual($0 as? Failure, .conflictingEntry) }
        XCTAssertThrowsError(try adapter.verify()) { XCTAssertEqual($0 as? Failure, .conflictingEntry) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.jsonURL.path))
        XCTAssertTrue(fixture.backupFiles.isEmpty)
    }

    func testFileChoiceFollowsWhichFilesExistAndWhichHasMCP() throws {
        let onlyJSONC = try OpenCodeMCPFixture()
        try onlyJSONC.write("{}", to: "opencode.jsonc")
        XCTAssertEqual(try onlyJSONC.adapter().plan().file, onlyJSONC.jsoncURL)

        for (jsonText, jsoncText, chosen) in [
            ("{\"mcp\": {}}", "{\"$schema\": \"https://opencode.ai/config.json\"}", "opencode.json"),
            ("{\"theme\": \"synthetic\"}", "// comment\n{\"mcp\": {},}", "opencode.jsonc"),
        ] {
            let fixture = try OpenCodeMCPFixture()
            try fixture.write(jsonText, to: "opencode.json")
            try fixture.write(jsoncText, to: "opencode.jsonc")
            try fixture.set("mode", "canned")
            try fixture.set("output", fixture.resolvedOutput(askkey: fixture.resolvedEntry()))
            let adapter = fixture.adapter()
            let plan = try adapter.plan()
            XCTAssertEqual(plan.file.lastPathComponent, chosen)
            XCTAssertTrue(try adapter.connect(plan).connected)
            let other = chosen == "opencode.json" ? "opencode.jsonc" : "opencode.json"
            // A schema-less file is never loaded by OpenCode, which would
            // stamp `$schema` into it; Ask Key writes only the chosen file.
            XCTAssertEqual(fixture.contents(other), chosen == "opencode.json" ? jsoncText : jsonText,
                           "Ask Key does not write the other file")
            XCTAssertEqual(try adapter.plan().state, .matching)
            XCTAssertTrue(try adapter.remove())
        }

        for (jsonText, jsoncText) in [("{\"mcp\": {}}", "{\"mcp\": {}}"), ("{}", "{\"theme\": \"synthetic\"}")] {
            let fixture = try OpenCodeMCPFixture()
            try fixture.write(jsonText, to: "opencode.json")
            try fixture.write(jsoncText, to: "opencode.jsonc")
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.plan() }, .ambiguousConfiguration)
            XCTAssertEqual(failure { try adapter.verify() }, .ambiguousConfiguration)
            XCTAssertEqual(failure { try adapter.remove() }, .ambiguousConfiguration)
            XCTAssertEqual(fixture.contents("opencode.json"), jsonText)
            XCTAssertEqual(fixture.contents("opencode.jsonc"), jsoncText)
            XCTAssertEqual(fixture.calls, ["--version", "--version"], "OpenCode loads no configuration")
        }
    }

    func testEntryStatesFollowTheWholeEntryInEitherShape() throws {
        let fixture = try OpenCodeMCPFixture()
        let command = "\"command\": [\"\(fixture.helper.path)\", \"mcp\"]"
        let cases: [(String, OpenCodeMCPPlan.State)] = [
            ("{\"servers\": {\"askkey\": {\"type\": \"local\", \(command)}}}", .matching),
            ("{\"servers\": {\"askkey\": {\(command), \"type\": \"local\", \"enabled\": true, \"disabled\": false}}}", .matching),
            ("{\"askkey\": {\"type\": \"local\", \(command)}}", .matching),
            ("{\"askkey\": {\"type\": \"local\", \(command), \"disabled\": false}}", .matching),
            ("{\"servers\": {\"askkey\": {\"type\": \"local\", \(command), \"environment\": {}}}}", .different),
            ("{\"servers\": {\"askkey\": {\"type\": \"local\", \(command), \"cwd\": \"/tmp\"}}}", .different),
            ("{\"askkey\": {\"type\": \"local\", \(command), \"timeout\": 5000}}", .matching),
            ("{\"askkey\": {\"type\": \"local\", \"command\": [\"\(fixture.helper.path)\", \"mcp\", \"--extra\"]}}", .different),
            ("{\"askkey\": {\"type\": \"local\", \"command\": [\"/synthetic/askkey\", \"mcp\"]}}", .different),
            ("{\"askkey\": {\"type\": \"remote\", \"url\": \"https://example.invalid/mcp\"}}", .different),
            ("{\"askkey\": {\(command)}}", .different),
            ("{\"askkey\": true}", .different),
            ("{\"servers\": {\"askkey\": {\"type\": \"local\", \(command), \"disabled\": true}}}", .disabled),
            ("{\"askkey\": {\"type\": \"local\", \(command), \"enabled\": false}}", .disabled),
            ("{\"askkey\": {\"type\": \"local\", \(command)}, \"servers\": {\"askkey\": {\"type\": \"local\", \(command)}}}", .duplicate),
            ("{\"servers\": {\"other\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}}}", .absent),
            ("{}", .absent),
        ]
        for (mcp, state) in cases {
            try fixture.write("// synthetic\n{\"mcp\": \(mcp),}\n", to: "opencode.jsonc")
            XCTAssertEqual(try fixture.adapter().plan().state, state, mcp)
        }
        try fixture.write("{\"theme\": \"synthetic\"}", to: "opencode.jsonc")
        XCTAssertEqual(try fixture.adapter().plan().state, .absent)

        for (mcp, expected) in [
            ("{\"servers\": {\"askkey\": {\"type\": \"local\", \(command), \"cwd\": \"/tmp\"}}}", Failure.conflictingEntry),
            ("{\"askkey\": {\"type\": \"local\", \(command), \"enabled\": false}}", .disabledEntry),
            ("{\"askkey\": {}, \"servers\": {\"askkey\": {}}}", .duplicateEntry),
        ] {
            let text = "{\"mcp\": \(mcp)}"
            try fixture.write(text, to: "opencode.jsonc")
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, expected)
            XCTAssertEqual(fixture.contents("opencode.jsonc"), text, "A conflict is left untouched")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
        XCTAssertFalse(fixture.calls.contains("debug config --pure"))
    }

    func testFilesThatDoNotParseStopSetup() throws {
        let invalid: [Data] = [
            Data("{\"mcp\": {}".utf8),
            Data("{\"mcp\": {}, \"mcp\": {}}".utf8),
            Data("[]".utf8),
            Data("{\"mcp\": []}".utf8),
            Data("{\"mcp\": {\"servers\": true}}".utf8),
            Data(),
            Data([0x7B, 0xFF, 0x7D]),
            Data("{/* unterminated }".utf8),
        ]
        for bytes in invalid {
            let fixture = try OpenCodeMCPFixture()
            try FileManager.default.createDirectory(at: fixture.configDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: fixture.jsonURL)
            XCTAssertEqual(chmod(fixture.jsonURL.path, 0o600), 0)
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.plan() }, .invalidConfiguration, String(decoding: bytes, as: UTF8.self))
            XCTAssertEqual(failure { try adapter.remove() }, .invalidConfiguration)
            XCTAssertEqual(try Data(contentsOf: fixture.jsonURL), bytes)
        }
        let both = try OpenCodeMCPFixture()
        try both.write("{\"mcp\": {}}", to: "opencode.json")
        try both.write("{\"mcp\": ", to: "opencode.jsonc")
        XCTAssertEqual(failure { try both.adapter().plan() }, .invalidConfiguration)
    }

    func testUnsafeFilesAndDirectoriesStopSetup() throws {
        let symlinked = try OpenCodeMCPFixture()
        let target = symlinked.root.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createDirectory(at: symlinked.configDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: symlinked.jsoncURL, withDestinationURL: target)
        XCTAssertEqual(failure { try symlinked.adapter().plan() }, .unsafeConfiguration)

        let linkedDirectory = try OpenCodeMCPFixture()
        let real = linkedDirectory.root.appendingPathComponent("real-config", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: linkedDirectory.home.appendingPathComponent(".config"),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: linkedDirectory.configDirectory, withDestinationURL: real)
        XCTAssertEqual(failure { try linkedDirectory.adapter().plan() }, .unsafeConfiguration)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])

        let writable = try OpenCodeMCPFixture()
        try writable.write("{}", mode: 0o664)
        XCTAssertEqual(failure { try writable.adapter().plan() }, .unsafeConfiguration)

        let openDirectory = try OpenCodeMCPFixture()
        try openDirectory.write("{}")
        XCTAssertEqual(chmod(openDirectory.configDirectory.path, 0o777), 0)
        XCTAssertEqual(failure { try openDirectory.adapter().plan() }, .unsafeConfiguration)

        let hardLinked = try OpenCodeMCPFixture()
        try hardLinked.write("{}")
        try FileManager.default.linkItem(at: hardLinked.jsonURL, to: hardLinked.root.appendingPathComponent("link.json"))
        XCTAssertEqual(failure { try hardLinked.adapter().plan() }, .unsafeConfiguration)
        XCTAssertEqual(hardLinked.contents(), "{}")
    }

    func testOpenCodesSchemaStampIsEmulatedExactly() {
        func stamped(_ text: String) -> String? {
            OpenCodeMCPEntry.schemaStamped(Data(text.utf8)).map { String(decoding: $0, as: UTF8.self) }
        }
        let prefix = "{\n  \"$schema\": \"https://opencode.ai/config.json\","
        XCTAssertEqual(stamped("\n \n{}"), prefix + "}", "Captured from OpenCode 1.19.6")
        XCTAssertEqual(stamped("{\"mcp\": {}}\n"), prefix + "\"mcp\": {}}\n")
        XCTAssertEqual(stamped("\u{FEFF}\r\n{\"a\": 1}"), prefix + "\"a\": 1}")
        XCTAssertNil(stamped("{\"$schema\": \"https://opencode.ai/config.json\"}"))
        XCTAssertNil(stamped("// comment\n{}"), "OpenCode writes a file that starts with a comment back unchanged")
        XCTAssertNil(stamped("{"))
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }
}
