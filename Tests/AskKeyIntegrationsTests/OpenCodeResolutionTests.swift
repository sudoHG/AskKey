import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

final class OpenCodeResolutionTests: XCTestCase {
    private let helper = "/synthetic/Ask Key.app/Contents/Helpers/askkey"
    private var expected: JSONCValue { OpenCodeMCPEntry(helperPath: helper).value }

    private func resolution(_ text: String) -> OpenCodeResolution {
        OpenCodeResolution(output: Data(text.utf8), expected: expected)
    }

    private func entry(_ extra: String = "") -> String {
        "{\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"]\(extra)}"
    }

    func testCapturedOpenCodeLayouts() {
        // OpenCode 1.19.6 prints a V2 entry flattened with "enabled": true,
        // a V1 entry as written, and "disabled": true as "enabled": false.
        XCTAssertEqual(resolution("{\"$schema\": \"https://opencode.ai/config.json\", \"mcp\": {\"askkey\": \(entry(", \"enabled\": true"))}, \"agent\": {}}"), .matching)
        XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": \(entry())}, \"username\": \"synthetic\"}"), .matching)
        XCTAssertEqual(resolution("{\"mcp\": {\"servers\": {\"askkey\": \(entry())}}}"), .matching, "A later layout")
        XCTAssertEqual(resolution("{\"mcp\": {\"other\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"], \"environment\": {\"TOKEN\": \"***\"}, \"enabled\": true}, \"askkey\": \(entry(", \"enabled\": true"))}}"), .matching)
    }

    func testAnyOtherResolvedEntryIsAnOverride() {
        for extra in [", \"enabled\": false", ", \"environment\": {\"TOKEN\": \"***\"}, \"enabled\": true",
                      ", \"cwd\": \"/tmp\"", ", \"timeout\": 5000", ", \"disabled\": false"] {
            XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": \(entry(extra))}}"), .overridden, extra)
        }
        XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": {\"type\": \"local\", \"command\": [\"/synthetic/other\", \"mcp\"]}}}"), .overridden)
        XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": {\"type\": \"remote\", \"url\": \"https://example.invalid\"}}}"), .overridden)
        XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": true}}"), .overridden)
        XCTAssertEqual(resolution("{\"mcp\": {\"askkey\": \(entry()), \"servers\": {\"askkey\": \(entry())}}}"), .overridden)
    }

    func testMissingAndUnreadableOutput() {
        XCTAssertEqual(resolution("{\"$schema\": \"https://opencode.ai/config.json\", \"agent\": {}}"), .missing)
        XCTAssertEqual(resolution("{\"mcp\": {\"other\": \(entry())}}"), .missing)
        XCTAssertEqual(resolution("{\"mcp\": {\"servers\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}}}"), .missing)
        for text in ["", "Error: synthetic", "[]", "{\"mcp\": []}", "{\"mcp\": {}} trailing",
                     "// comment\n{\"mcp\": {\"askkey\": \(entry())}}", "{\"mcp\": {}, \"mcp\": {}}"] {
            XCTAssertEqual(resolution(text), .unreadable, text)
        }
        XCTAssertEqual(OpenCodeResolution(output: Data([0x7B, 0xFF, 0x7D]), expected: expected), .unreadable)
    }

    func testProviderKeyNeverReachesAResultOrAnError() throws {
        var values: [String] = []
        func record(_ body: () throws -> Any) {
            do { values.append(String(reflecting: try body())) } catch { values.append(String(reflecting: error)) }
        }
        let fixture = try OpenCodeMCPFixture()
        // The user's own file holds a provider key too, so a leftover backup
        // or temporary would carry it.
        try fixture.write("{\"$schema\": \"https://opencode.ai/config.json\", "
            + "\"provider\": {\"synthetic\": {\"options\": {\"apiKey\": \"\(OpenCodeMCPFixture.secret)\"}}}}\n")
        let outputs: [(mode: String, output: String)] = [
            ("resolve", ""),
            ("fail", ""),
            ("huge", ""),
            ("canned", "Error: \(OpenCodeMCPFixture.secret)"),
            ("canned", fixture.resolvedOutput(askkey: nil)),
            ("canned", fixture.resolvedOutput(askkey: fixture.resolvedEntry(", \"environment\": {\"KEY\": \"\(OpenCodeMCPFixture.secret)\"}"))),
            ("canned", fixture.resolvedOutput(askkey: fixture.resolvedEntry())),
        ]
        for (mode, output) in outputs {
            try fixture.set("mode", mode)
            try fixture.set("output", output)
            let adapter = fixture.adapter()
            record { try adapter.plan() }
            record { try adapter.connect(adapter.plan()) }
            record { try adapter.verify() }
            record { try adapter.remove() }
        }
        try fixture.set("mode", "sleep")
        try fixture.write("{\"provider\": {\"synthetic\": {\"options\": {\"apiKey\": \"\(OpenCodeMCPFixture.secret)\"}}}, "
            + "\"mcp\": {\"servers\": {\"askkey\": \(fixture.resolvedEntry(""))}}}")
        record { try fixture.adapter(timeout: 1).verify() }
        try fixture.set("version", "1.19.6 \(OpenCodeMCPFixture.secret)\n")
        record { try fixture.adapter().plan() }

        XCTAssertEqual(values.count, outputs.count * 4 + 2)
        XCTAssertTrue(values.contains { $0.contains("client_unreadable") })
        XCTAssertTrue(values.contains { $0.contains("client_override") })
        for value in values {
            XCTAssertFalse(value.contains("SECRET"), value)
            XCTAssertFalse(value.contains("provider"), value)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.configDirectory.path),
                       ["opencode.json"], "No temporary is left next to the file")
        XCTAssertTrue(try XCTUnwrap(fixture.contents()).contains(OpenCodeMCPFixture.secret))
        XCTAssertEqual(fixture.backupFiles, [], "No backup of the file is left behind")
        XCTAssertFalse(fixture.debugDirectories.isEmpty)
        for directory in fixture.debugDirectories + fixture.versionHomes {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory), "The private directory is removed")
        }
    }

    func testDebugConfigRunsInAPrivateEmptyDirectoryWithAFixedEnvironment() throws {
        let overrides = ["OPENCODE_CONFIG": "/synthetic/opencode.json", "OPENCODE_CONFIG_DIR": "/synthetic",
                         "OPENCODE_CONFIG_CONTENT": "{}", "XDG_CONFIG_HOME": "/synthetic/config",
                         "NODE_OPTIONS": "--require=/synthetic/inject.js"]
        let original = overrides.keys.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        for (key, value) in overrides { setenv(key, value, 1) }
        defer {
            for (key, value) in original {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let fixture = try OpenCodeMCPFixture()
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected, "The fake exits non-zero on any leaked variable")
        XCTAssertTrue(try adapter.verify().connected)
        XCTAssertEqual(fixture.calls, ["--version", "--version", "debug config --pure", "--version", "debug config --pure"])
        XCTAssertEqual(fixture.mcpCalls, [], "opencode mcp list starts every server and is never run")
        let directories = fixture.debugDirectories
        XCTAssertEqual(directories.count, 2)
        XCTAssertNotEqual(directories[0], directories[1], "Each run gets its own directory")
        for directory in directories {
            XCTAssertTrue(URL(fileURLWithPath: directory).lastPathComponent.hasPrefix("askkey-opencode-"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        }
        XCTAssertEqual(fixture.versionHomes.count, 3, "Each --version run gets a disposable home")
        XCTAssertFalse(fixture.versionHomes.contains { FileManager.default.fileExists(atPath: $0) })
    }
}
