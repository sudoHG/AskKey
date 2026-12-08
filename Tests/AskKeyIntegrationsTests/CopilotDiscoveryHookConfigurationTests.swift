import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

/// Ask Key's owned GitHub Copilot hook file, `~/.copilot/hooks/askkey-discovery.json`
/// (ADR 0016), in a temporary home.
final class CopilotDiscoveryHookConfigurationTests: XCTestCase {
    private let official = URL(fileURLWithPath: "/Applications/Ask Key.app/Contents/Helpers/askkey")
    private let matcher = "^(bash|askkey[-/]list_credentials)$"

    func testDefinitionRunsTheGuardedCommandForEachCopilotEvent() throws {
        let client = CommandDiscoveryClient.copilot
        XCTAssertEqual(client.format, .copilotOwned)
        XCTAssertEqual(client.commandForm, .guarded)
        XCTAssertEqual(client.hooksURL(home: URL(fileURLWithPath: "/synthetic/home")).path,
                       "/synthetic/home/.copilot/hooks/askkey-discovery.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: client.definition(helper: official)) as? NSDictionary)
        let guarded = "test -x '/Applications/Ask Key.app/Contents/Helpers/askkey' || exit 0; "
            + "'/Applications/Ask Key.app/Contents/Helpers/askkey' hook copilot || exit 0"
        let prompt: [String: Any] = ["type": "command", "bash": guarded, "timeoutSec": 3]
        let tool = prompt.merging(["matcher": matcher]) { _, new in new }
        XCTAssertEqual(root, [
            "version": 1,
            "hooks": [
                "userPromptSubmitted": [prompt],
                "preToolUse": [tool], "postToolUse": [tool], "postToolUseFailure": [tool],
            ],
        ] as NSDictionary)
    }

    func testMatcherAsCopilotAppliesItSelectsOnlyTheShellAndCatalogTools() throws {
        // Copilot requires the whole tool name to match.
        let expression = try NSRegularExpression(pattern: "^(?:\(matcher))$")
        func matches(_ name: String) -> Bool {
            expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        for name in ["bash", "askkey-list_credentials", "askkey/list_credentials"] {
            XCTAssertTrue(matches(name), name)
        }
        for name in ["Bash", "powershell", "bash2", "askkey-run", "askkey-list_credentials2",
                     "other-list_credentials", "askkey__list_credentials", "mcp__askkey__list_credentials"] {
            XCTAssertFalse(matches(name), name)
        }
    }

    func testOwnedFileIsCreatedPrivatelyAndIsIdempotent() throws {
        let home = try temporaryDirectory()
        let configuration = try configuration(home: home)
        let plan = try configuration.preview()
        XCTAssertTrue(plan.changed)
        XCTAssertNil(plan.before)
        XCTAssertEqual(plan.summary, "Add Ask Key's GitHub Copilot discovery command hook.")
        XCTAssertFalse(try configuration.hasExpectedHook())

        try configuration.apply(plan: plan)
        let hooks = home.appendingPathComponent(".copilot/hooks/askkey-discovery.json")
        XCTAssertEqual(try Data(contentsOf: hooks), plan.after)
        XCTAssertEqual(try mode(of: hooks), 0o600)
        XCTAssertEqual(try mode(of: hooks.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try mode(of: home.appendingPathComponent(".copilot")), 0o700)
        XCTAssertTrue(try configuration.hasExpectedHook())
        let second = try configuration.preview()
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.after, plan.after)
    }

    func testEquivalentFileIsKeptAndUnknownOrCustomizedFilesAreLeftUntouched() throws {
        let expected = try JSONSerialization.jsonObject(with: CommandDiscoveryClient.copilot.definition(helper: official))
        let compact = try JSONSerialization.data(withJSONObject: expected)
        let home = try temporaryDirectory()
        let hooks = try write(compact, home: home)
        let kept = try configuration(home: home)
        XCTAssertFalse(try kept.preview().changed)
        XCTAssertTrue(try kept.hasExpectedHook())
        XCTAssertEqual(try Data(contentsOf: hooks), compact)

        var plain = try XCTUnwrap(expected as? [String: Any])
        var events = try XCTUnwrap(plain["hooks"] as? [String: Any])
        events["preToolUse"] = [["type": "command", "bash": "'/Applications/Ask Key.app/Contents/Helpers/askkey' hook copilot",
                                 "timeoutSec": 3, "matcher": matcher]]
        plain["hooks"] = events
        var renamed = try XCTUnwrap(expected as? [String: Any])
        events = try XCTUnwrap(renamed["hooks"] as? [String: Any])
        events["userPromptSubmitted"] = [["type": "command", "command": "/synthetic/askkey hook copilot"]]
        renamed["hooks"] = events
        let cases: [([String: Any], CommandDiscoveryHookConfigurationError)] = [
            (plain, .customHookMismatch),
            (renamed, .customHookMismatch),
            (["version": 1, "hooks": ["sessionStart": [["type": "command", "bash": "/usr/bin/true"]]]], .ownedFileConflict),
        ]
        for (content, error) in cases {
            let home = try temporaryDirectory()
            let data = try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])
            let hooks = try write(data, home: home)
            let configuration = try configuration(home: home)
            XCTAssertThrowsError(try configuration.preview()) { XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, error) }
            XCTAssertThrowsError(try configuration.hasExpectedHook()) { XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, error) }
            XCTAssertEqual(try Data(contentsOf: hooks), data)
        }
    }

    func testSharedWritableOrLinkedFilesAndDirectoriesAreRejected() throws {
        let expected = try CommandDiscoveryClient.copilot.definition(helper: official)
        func assertUnsafe(_ configuration: CommandDiscoveryHookConfiguration, _ label: String) {
            let operations: [() throws -> Void] = [{ _ = try configuration.preview() },
                                                   { _ = try configuration.hasExpectedHook() }]
            for operation in operations {
                XCTAssertThrowsError(try operation(), label) {
                    XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .unsafeHooksFile, label)
                }
            }
        }

        let writable = try temporaryDirectory()
        let writableFile = try write(expected, home: writable)
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: writableFile.path)
        assertUnsafe(try configuration(home: writable), "0664 file")
        XCTAssertEqual(try Data(contentsOf: writableFile), expected)

        let linked = try temporaryDirectory()
        let linkedFile = try write(expected, home: linked)
        try FileManager.default.linkItem(at: linkedFile, to: linked.appendingPathComponent("second-link.json"))
        assertUnsafe(try configuration(home: linked), "hard link")

        for existing in [false, true] {
            let home = try temporaryDirectory()
            let hooks = CommandDiscoveryClient.copilot.hooksURL(home: home)
            if existing { _ = try write(expected, home: home) } else {
                try FileManager.default.createDirectory(at: hooks.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o775],
                                                  ofItemAtPath: hooks.deletingLastPathComponent().path)
            assertUnsafe(try configuration(home: home), existing ? "0600 file in 0775 directory" : "0775 directory")
            XCTAssertEqual(FileManager.default.fileExists(atPath: hooks.path), existing)
        }

        let home = try temporaryDirectory()
        let configuration = try configuration(home: home)
        let plan = try configuration.preview()
        let directory = CommandDiscoveryClient.copilot.hooksURL(home: home).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o775])
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try configuration.apply(plan: plan)) {
            XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .unsafeHooksFile)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: CommandDiscoveryClient.copilot.hooksURL(home: home).path))
    }

    func testDuplicateKeysAreRejectedAndTheCanonicalFileParsesStrictly() throws {
        let home = try temporaryDirectory()
        let configuration = try configuration(home: home)
        let plan = try configuration.preview()
        let canonical = try XCTUnwrap(plan.after)
        XCTAssertTrue(String(decoding: canonical, as: UTF8.self).contains(#"\/"#))
        XCTAssertEqual(canonical.last, 0x0A)
        XCTAssertNoThrow(try JSONCDocument(canonical, syntax: .json))
        try configuration.apply(plan: plan)
        XCTAssertTrue(try configuration.hasExpectedHook())

        let text = String(decoding: canonical, as: UTF8.self)
        let member = try XCTUnwrap(text.range(of: #""bash" : "#))
        let lineEnd = try XCTUnwrap(text[member.upperBound...].firstIndex(of: "\n"))
        let other = #""bash" : "\/usr\/bin\/true","#
        let otherFirst = text.replacingCharacters(in: member.lowerBound..<member.lowerBound, with: other + "\n")
        let otherLast = text.replacingCharacters(in: text.index(after: lineEnd)..<text.index(after: lineEnd),
                                                 with: other + "\n")
        for duplicated in [otherFirst, otherLast] {
            let home = try temporaryDirectory()
            let hooks = try write(Data(duplicated.utf8), home: home)
            let configuration = try self.configuration(home: home)
            XCTAssertThrowsError(try configuration.preview()) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .invalidHooksFile)
            }
            XCTAssertThrowsError(try configuration.hasExpectedHook()) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .invalidHooksFile)
            }
            XCTAssertEqual(try Data(contentsOf: hooks), Data(duplicated.utf8))
        }
    }

    func testHelperMustAdvertiseCopilotBeforeTheFileIsWritten() throws {
        let root = try temporaryDirectory()
        let supported = #"{"protocolVersion":1,"clients":["cursor","grok","claude","codex","copilot"]}"#
        XCTAssertNoThrow(try CommandDiscoveryClient.copilot.verifyHelper(
            helper(in: root, named: "supported", printing: supported), workingDirectory: root))
        for (name, output, status) in [
            ("older", #"{"protocolVersion":1,"clients":["cursor","grok","claude","codex"]}"#, 0),
            ("newer-protocol", #"{"protocolVersion":2,"clients":["copilot"]}"#, 0),
            ("failing", supported, 1),
        ] {
            let helper = try helper(in: root, named: name, printing: output, status: status)
            XCTAssertThrowsError(try CommandDiscoveryClient.copilot.verifyHelper(helper, workingDirectory: root)) {
                XCTAssertEqual($0 as? CommandDiscoveryIntegrationError, .helperUnsupported, name)
            }
        }
        XCTAssertNoThrow(try CommandDiscoveryClient.copilot.verifyHelper(
            Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("askkey"),
            workingDirectory: root))
    }

    func testWrittenHandlerRunsTheShippedHelperThroughShell() throws {
        let root = try temporaryDirectory()
        let directory = root.appendingPathComponent("Ask Key's.app/Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let helper = directory.appendingPathComponent("askkey")
        let definition = try XCTUnwrap(JSONSerialization.jsonObject(
            with: CommandDiscoveryClient.copilot.definition(helper: helper)) as? [String: Any])
        let hooks = try XCTUnwrap(definition["hooks"] as? [String: [[String: Any]]])
        let command = try XCTUnwrap(hooks["preToolUse"]?.first?["bash"] as? String)
        let ssh = try JSONSerialization.data(withJSONObject: [
            "sessionId": "synthetic-session", "timestamp": 1_796_000_000_000, "cwd": "/synthetic/project",
            "toolCallId": "synthetic-call", "toolName": "bash", "toolArgs": ["command": "ssh example.invalid uptime"],
        ])

        let missing = try run(command, input: ssh, root: root)
        XCTAssertEqual(missing.status, 0)
        XCTAssertTrue(missing.stdout.isEmpty, "A missing helper gives the neutral result")

        try FileManager.default.copyItem(
            at: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("askkey"), to: helper)
        let present = try run(command, input: ssh, root: root)
        XCTAssertEqual(present.status, 0)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: present.stdout) as? [String: Any])
        XCTAssertEqual(response["permissionDecision"] as? String, "deny")
        XCTAssertTrue((response["permissionDecisionReason"] as? String ?? "").contains("list_credentials"))
    }

    // MARK: Helpers

    private func configuration(home: URL) throws -> CommandDiscoveryHookConfiguration {
        try CommandDiscoveryClient.copilot.configuration(
            home: home, helper: official,
            backupDirectory: home.appendingPathComponent("support/client-backups/copilot-discovery"))
    }

    private func write(_ data: Data, home: URL) throws -> URL {
        let hooks = CommandDiscoveryClient.copilot.hooksURL(home: home)
        try FileManager.default.createDirectory(at: hooks.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: hooks)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hooks.path)
        return hooks
    }

    private func helper(in root: URL, named name: String, printing output: String, status: Int = 0) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data("#!/bin/sh\nprintf '%s\\n' '\(output)'\nexit \(status)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("askkey-copilot-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try physicalTestDirectory(directory)
    }

    private func mode(of url: URL) throws -> UInt16 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return info.st_mode & 0o777
    }

    /// Runs hook text as Copilot does on macOS, through bash, with the event
    /// on stdin and a private debug run directory for turn state.
    private func run(_ command: String, input: Data, root: URL) throws -> (status: Int32, stdout: Data) {
        let state = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("ASKKEY_") }
            .merging(["ASKKEY_DEBUG_RUN_DIRECTORY": state.path]) { _, fixture in fixture }
        let inputFile = root.appendingPathComponent("event-\(UUID().uuidString).json")
        try input.write(to: inputFile)
        let stdin = try FileHandle(forReadingFrom: inputFile)
        defer { try? stdin.close() }
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}
