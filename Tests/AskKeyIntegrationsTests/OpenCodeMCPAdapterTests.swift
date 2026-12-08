import Darwin
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations

final class OpenCodeMCPAdapterTests: XCTestCase {
    private typealias Failure = OpenCodeMCPError

    func testMissingFilesCreateAPrivateOpenCodeJSONVerifiedThroughOpenCode() throws {
        let fixture = try OpenCodeMCPFixture()
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        XCTAssertEqual(plan.state, .absent)
        XCTAssertEqual(plan.version, "1.19.6")
        XCTAssertEqual(plan.file, fixture.jsonURL)
        XCTAssertNil(plan.fingerprint)
        for created in [".config", ".local"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent(created).path),
                           "opencode --version gets a disposable home, so planning creates nothing in the user's")
        }
        XCTAssertEqual(fixture.versionHomes.count, 1)
        XCTAssertFalse(fixture.versionHomes.contains { FileManager.default.fileExists(atPath: $0) })

        let status = try adapter.connect(plan)
        XCTAssertEqual(status, .init(connected: true, reason: "ok", version: "1.19.6",
                                     helperVersion: AskKeyVersion.current))
        XCTAssertEqual(fixture.contents(), "{\n  \"$schema\": \"https://opencode.ai/config.json\",\n"
            + "  \"mcp\": {\n    \"servers\": {\n      \(fixture.expectedEntry(indent: "      "))\n    }\n  }\n}\n")
        XCTAssertEqual(fixture.mode(of: fixture.jsonURL), 0o600)
        XCTAssertEqual(fixture.mode(of: fixture.configDirectory), 0o700)
        XCTAssertEqual(fixture.mode(of: fixture.home.appendingPathComponent(".config")), 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.jsoncURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path), "A created file needs no backup")
        XCTAssertEqual(fixture.calls, ["--version", "--version", "debug config --pure"])
        XCTAssertEqual(fixture.mcpCalls, [])
        XCTAssertEqual(fixture.lines("helper-calls"), ["mcp", "health"])
        let requests = fixture.lines("requests")
        XCTAssertEqual(requests.count, 2)
        let initialize = try JSONSerialization.jsonObject(with: Data(requests[0].utf8)) as? [String: Any]
        let clientInfo = (initialize?["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        XCTAssertEqual(clientInfo?["name"] as? String, "opencode")
        XCTAssertEqual(try adapter.plan().state, .matching)
        XCTAssertTrue(try adapter.verify().connected)
    }

    func testTheFileOpenCodeCreatesOnFirstRunGetsTheEntry() throws {
        let fixture = try OpenCodeMCPFixture()
        // Written by OpenCode 1.19.6 when no global configuration exists.
        let created = "{\n  \"$schema\": \"https://opencode.ai/config.json\"\n}"
        try fixture.write(created, to: "opencode.jsonc", mode: 0o644)
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        XCTAssertEqual(fixture.contents("opencode.jsonc"), "{\n  \"$schema\": \"https://opencode.ai/config.json\",\n"
            + "  \"mcp\": {\n    \"servers\": {\n      \(fixture.expectedEntry(indent: "      "))\n    }\n  }\n}")
        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.contents("opencode.jsonc"), "{\n  \"$schema\": \"https://opencode.ai/config.json\",\n"
            + "  \"mcp\": {\n    \"servers\": {\n    }\n  }\n}")
    }

    func testJSONCFileGetsOnlyTheOwnedMemberAndKeepsItsMode() throws {
        let fixture = try OpenCodeMCPFixture()
        let before = """
        // OpenCode settings
        {
          "theme": "synthetic", // trailing comment
          "mcp": {
            /* other servers */
            "other": {"type": "local", "command": ["/usr/bin/true"], "environment": {"TOKEN": "synthetic"}},
          },
          "$schema": "https://opencode.ai/config.json",
        }

        """
        try fixture.write(before, to: "opencode.jsonc", mode: 0o644)
        try fixture.set("mode", "canned")
        try fixture.set("output", fixture.resolvedOutput(askkey: fixture.resolvedEntry()))
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        XCTAssertEqual(plan.file, fixture.jsoncURL)
        XCTAssertTrue(try adapter.connect(plan).connected)
        XCTAssertEqual(fixture.contents("opencode.jsonc"), """
        // OpenCode settings
        {
          "theme": "synthetic", // trailing comment
          "mcp": {
            /* other servers */
            "other": {"type": "local", "command": ["/usr/bin/true"], "environment": {"TOKEN": "synthetic"}},
            "servers": {
              \(fixture.expectedEntry(indent: "      "))
            },
          },
          "$schema": "https://opencode.ai/config.json",
        }

        """)
        XCTAssertEqual(fixture.mode(of: fixture.jsoncURL), 0o644)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.jsonURL.path))
        XCTAssertEqual(fixture.backupFiles, [], "A verified connect deletes its backup")

        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.backupFiles, [], "A verified removal deletes its backup")
        XCTAssertEqual(fixture.contents("opencode.jsonc"), before.replacingOccurrences(
            of: "\"environment\": {\"TOKEN\": \"synthetic\"}},\n",
            with: "\"environment\": {\"TOKEN\": \"synthetic\"}},\n    \"servers\": {\n    },\n"
        ), "Only Ask Key's member is removed; the container it needed stays")
    }

    func testRemovalAfterConnectRestoresEveryByteWhenServersExisted() throws {
        let fixture = try OpenCodeMCPFixture()
        let before = "{\r\n\t\"$schema\": \"https://opencode.ai/config.json\",\r\n\t\"mcp\": {\r\n\t\t\"servers\": {\r\n"
            + "\t\t\t\"other\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}\r\n\t\t}\r\n\t}\r\n}\r\n"
        try fixture.write(before, mode: 0o640)
        let adapter = fixture.adapter()
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        let entry = "\t\t\t\"askkey\": {\r\n\t\t\t\t\"type\": \"local\",\r\n\t\t\t\t\"command\": [\r\n\t\t\t\t\t\""
            + fixture.helper.path + "\",\r\n\t\t\t\t\t\"mcp\"\r\n\t\t\t\t]\r\n\t\t\t}"
        XCTAssertEqual(fixture.contents(), before.replacingOccurrences(
            of: "[\"/usr/bin/true\"]}\r\n", with: "[\"/usr/bin/true\"]},\r\n" + entry + "\r\n"
        ))
        XCTAssertEqual(fixture.mode(of: fixture.jsonURL), 0o640)
        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.contents(), before, "Removal restores every byte")
        XCTAssertEqual(fixture.mode(of: fixture.jsonURL), 0o640)
        XCTAssertFalse(try adapter.remove())
    }

    func testMatchingEntryIsVerifiedWithoutWriting() throws {
        let cases: [(entry: (OpenCodeMCPFixture) -> String, canned: Bool)] = [
            ({ "\"servers\": {\"askkey\": {\"command\": [\"\($0.helper.path)\", \"mcp\"], \"type\": \"local\"}}" }, false),
            ({ "\"askkey\": {\"type\": \"local\", \"command\": [\"\($0.helper.path)\", \"mcp\"], \"enabled\": true}" }, false),
            ({ "\"servers\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\($0.helper.path)\", \"mcp\"], \"disabled\": false}}" }, true),
        ]
        for (entry, canned) in cases {
            let fixture = try OpenCodeMCPFixture()
            try fixture.write("{\"$schema\": \"https://opencode.ai/config.json\", \"mcp\": {\(entry(fixture))}}")
            if canned {
                try fixture.set("mode", "canned")
                try fixture.set("output", fixture.resolvedOutput(askkey: fixture.resolvedEntry()))
            }
            let inode = fixture.inode(of: fixture.jsonURL)
            let adapter = fixture.adapter()
            let plan = try adapter.plan()
            XCTAssertEqual(plan.state, .matching)
            XCTAssertTrue(try adapter.connect(plan).connected)
            XCTAssertEqual(fixture.inode(of: fixture.jsonURL), inode, "The file was not replaced")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
        }
    }

    func testEditBetweenPlanAndConnectStopsWithoutWriting() throws {
        let fixture = try OpenCodeMCPFixture()
        try fixture.write("{\"mcp\": {}}\n")
        let adapter = fixture.adapter()
        let plan = try adapter.plan()
        try fixture.write("{\"mcp\": {\"user\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}}}\n")
        XCTAssertEqual(failure { try adapter.connect(plan) }, .configurationChanged)
        XCTAssertEqual(fixture.contents(), "{\"mcp\": {\"user\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}}}\n")

        let missing = try OpenCodeMCPFixture()
        let absentPlan = try missing.adapter().plan()
        try missing.write("{\"theme\": \"synthetic\"}", to: "opencode.jsonc")
        XCTAssertEqual(failure { try missing.adapter().connect(absentPlan) }, .configurationChanged)
        XCTAssertEqual(missing.contents("opencode.jsonc"), "{\"theme\": \"synthetic\"}")
        XCTAssertNil(missing.contents())
        XCTAssertTrue(missing.backupFiles.isEmpty)
    }

    func testClientChecksAndOverridesRollBack() throws {
        let cases: [(mode: String, output: (OpenCodeMCPFixture) -> String, reason: String)] = [
            ("canned", { $0.resolvedOutput(askkey: nil) }, "client_mismatch"),
            ("canned", { $0.resolvedOutput(askkey: $0.resolvedEntry(", \"enabled\": false")) }, "client_override"),
            ("canned", { $0.resolvedOutput(askkey: $0.resolvedEntry(", \"environment\": {\"TOKEN\": \"***\"}, \"enabled\": true")) }, "client_override"),
            ("canned", { _ in "{\"mcp\": {\"askkey\": {\"type\": \"remote\", \"url\": \"https://example.invalid/mcp\", \"enabled\": true}}}" }, "client_override"),
            ("canned", { _ in "Error: \(OpenCodeMCPFixture.secret)\n" }, "client_unreadable"),
            ("fail", { _ in "" }, "client_unreadable"),
            ("huge", { _ in "" }, "client_unreadable"),
        ]
        for (mode, output, reason) in cases {
            for existing in [true, false] {
                let fixture = try OpenCodeMCPFixture()
                let before = "{\n  \"$schema\": \"https://opencode.ai/config.json\",\n  \"mcp\": {}\n}\n"
                if existing { try fixture.write(before, mode: 0o640) }
                try fixture.set("mode", mode)
                try fixture.set("output", output(fixture))
                let adapter = fixture.adapter()
                XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed(reason), "\(reason)")
                if existing {
                    XCTAssertEqual(fixture.contents(), before)
                    XCTAssertEqual(fixture.mode(of: fixture.jsonURL), 0o640)
                } else {
                    XCTAssertNil(fixture.contents(), "A file Ask Key created is removed")
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.configDirectory.path), [])
                }
                XCTAssertEqual(fixture.lines("helper-calls"), [], "OpenCode's check runs before the helper")
                XCTAssertEqual(fixture.backupFiles, [], "A successful rollback deletes its backup")
            }
        }
    }

    func testUntrustedHelperStopsBeforeWriting() throws {
        for existing in [true, false] {
            let fixture = try OpenCodeMCPFixture()
            if existing { try fixture.write("{\"$schema\": \"https://opencode.ai/config.json\"}") }
            let adapter = fixture.adapter(signing: CodexHelperSigning { _ in false })
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed("helper_signature"))
            XCTAssertEqual(fixture.contents(), existing ? "{\"$schema\": \"https://opencode.ai/config.json\"}" : nil)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
            XCTAssertFalse(fixture.calls.contains("debug config --pure"))
            XCTAssertEqual(fixture.lines("helper-calls"), [])
        }
    }

    func testHelperAndBrokerFailuresRollBack() throws {
        for (helperMode, reason) in [("malformed", "helper_contract"), ("unhealthy", "broker_unhealthy")] {
            let fixture = try OpenCodeMCPFixture()
            try fixture.write("{\"$schema\": \"https://opencode.ai/config.json\"}")
            try fixture.set("helper-mode", helperMode)
            let adapter = fixture.adapter()
            XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed(reason))
            XCTAssertEqual(fixture.contents(), "{\"$schema\": \"https://opencode.ai/config.json\"}")
            XCTAssertEqual(fixture.backupFiles, [])
            XCTAssertEqual(try adapter.plan().state, .absent)
        }
    }

    func testTimedOutResolutionRollsBack() throws {
        let fixture = try OpenCodeMCPFixture()
        try fixture.write("{\"$schema\": \"https://opencode.ai/config.json\"}")
        try fixture.set("mode", "sleep")
        let adapter = fixture.adapter(timeout: 1)
        XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .timeout)
        XCTAssertEqual(fixture.contents(), "{\"$schema\": \"https://opencode.ai/config.json\"}")
        XCTAssertEqual(fixture.backupFiles, [])
    }

    func testOpenCodesSchemaStampIsStillRolledBack() throws {
        let fixture = try OpenCodeMCPFixture()
        let before = "{\"mcp\": {}}\n"
        try fixture.write(before)
        try fixture.set("mode", "stamp")
        try fixture.set("helper-mode", "malformed")
        let adapter = fixture.adapter()
        XCTAssertEqual(failure { try adapter.connect(adapter.plan()) }, .verificationFailed("helper_contract"))
        XCTAssertEqual(fixture.contents(), before, "Ask Key's write with OpenCode's stamp is undone")
        XCTAssertEqual(fixture.backupFiles, [])

        try fixture.set("helper-mode", "ok")
        XCTAssertTrue(try adapter.connect(adapter.plan()).connected)
        XCTAssertTrue(try XCTUnwrap(fixture.contents()).hasPrefix("{\n  \"$schema\": \"https://opencode.ai/config.json\",\"mcp\": {"))
        XCTAssertTrue(try adapter.remove())
        XCTAssertEqual(fixture.contents(), "{\n  \"$schema\": \"https://opencode.ai/config.json\",\"mcp\": {\"servers\": {}}}\n")
        XCTAssertEqual(fixture.backupFiles, [])
    }

    func testAStampThatDiffersByOneByteOrInModeIsNotRolledBack() throws {
        for mode in ["stamp-near", "stamp-mode"] {
            let fixture = try OpenCodeMCPFixture()
            let before = "{\"mcp\": {}}\n"
            try fixture.write(before)
            try fixture.set("mode", mode)
            try fixture.set("helper-mode", "malformed")
            let adapter = fixture.adapter()
            guard case .rollbackFailed(let original, let cleanup, let backup)? = failure({ try adapter.connect(adapter.plan()) }) else {
                XCTFail("Expected a rollback failure for \(mode)")
                continue
            }
            XCTAssertEqual(original, .verificationFailed("helper_contract"))
            XCTAssertEqual(cleanup, .restoreFailed)
            XCTAssertNotEqual(fixture.contents(), before, "The file is left alone")
            XCTAssertTrue(try XCTUnwrap(fixture.contents()).contains("\"askkey\""))
            XCTAssertEqual(fixture.backupFiles.count, 1, "Incomplete recovery keeps the backup")
            XCTAssertEqual(try backup.map { try String(contentsOf: $0, encoding: .utf8) }, before)
        }
    }

    func testRollbackConflictKeepsTheOtherWritersFileAndTheBackup() throws {
        let fixture = try OpenCodeMCPFixture()
        try fixture.write("{\"mcp\": {}}")
        try fixture.set("mode", "other-writer")
        let adapter = fixture.adapter()
        guard case .rollbackFailed(let original, let cleanup, let backup)? = failure({ try adapter.connect(adapter.plan()) }) else {
            return XCTFail("Expected a rollback failure")
        }
        XCTAssertEqual(original, .verificationFailed("client_mismatch"))
        XCTAssertEqual(cleanup, .restoreFailed)
        XCTAssertEqual(fixture.contents(), "{\"other-writer\": true}\n", "The other writer's file is left alone")
        XCTAssertEqual(try backup.map { try String(contentsOf: $0, encoding: .utf8) }, "{\"mcp\": {}}")
        XCTAssertEqual(fixture.backupFiles.count, 1)
    }

    func testVerifyReportsTheEntryWithoutWritingOrLoadingOpenCode() throws {
        let fixture = try OpenCodeMCPFixture()
        XCTAssertEqual(try fixture.adapter().verify().reason, "not_configured")
        let helper = fixture.helper.path
        for (text, reason) in [
            ("{\"mcp\": {\"servers\": {\"askkey\": {\"type\": \"local\", \"command\": [\"/synthetic/other\", \"mcp\"]}}}}", "configuration_conflict"),
            ("{\"mcp\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"]}, \"servers\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"]}}}}", "configuration_conflict"),
            ("{\"mcp\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"], \"enabled\": false}}}", "configuration_disabled"),
            ("{\"mcp\": {\"other\": {\"type\": \"local\", \"command\": [\"/usr/bin/true\"]}}}", "not_configured"),
        ] {
            try fixture.write(text)
            XCTAssertEqual(try fixture.adapter().verify().reason, reason)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.backups.path))
        XCTAssertEqual(fixture.calls.filter { $0 != "--version" }, [], "OpenCode loads no configuration without an entry")
        XCTAssertEqual(fixture.lines("helper-calls"), [], "Without a matching entry the helper is not probed")
    }

    func testRemoveTakesOnlyAnExactEntryAndNeedsNoClient() throws {
        let fixture = try OpenCodeMCPFixture(cli: false)
        let adapter = fixture.adapter()
        XCTAssertFalse(try adapter.remove())
        XCTAssertNil(fixture.contents())
        let helper = fixture.helper.path
        try fixture.write("{\"mcp\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"]}, \"other\": {}}}")
        XCTAssertTrue(try adapter.remove(), "Uninstall does not need OpenCode installed")
        XCTAssertEqual(fixture.contents(), "{\"mcp\": {\"other\": {}}}")
        XCTAssertFalse(try adapter.remove())

        for (text, expected) in [
            ("{\"mcp\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"], \"cwd\": \"/tmp\"}}}", Failure.conflictingEntry),
            ("{\"mcp\": {\"servers\": {\"askkey\": {\"type\": \"local\", \"command\": [\"\(helper)\", \"mcp\"], \"disabled\": true}}}}", .disabledEntry),
            ("{\"mcp\": {\"askkey\": {}, \"servers\": {\"askkey\": {}}}}", .duplicateEntry),
        ] {
            try fixture.write(text)
            XCTAssertEqual(failure { try adapter.remove() }, expected)
            XCTAssertEqual(fixture.contents(), text)
        }
        XCTAssertEqual(fixture.backupFiles, [], "The verified removal deleted its backup; conflicts took none")
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }
}
