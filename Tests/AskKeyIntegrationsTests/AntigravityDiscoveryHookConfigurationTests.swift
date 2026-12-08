import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

/// Ask Key's member `askkey-discovery` of a synthetic
/// `~/.gemini/config/hooks.json` (ADR 0016, Option B). No real client
/// directory is read or written.
final class AntigravityDiscoveryHookConfigurationTests: XCTestCase {
    private static let helper = URL(fileURLWithPath: "/signed/Ask Key.app/Contents/Helpers/askkey")
    private static let guarded = "test -x '/signed/Ask Key.app/Contents/Helpers/askkey' || exit 0; "
        + "'/signed/Ask Key.app/Contents/Helpers/askkey' hook antigravity || exit 0"
    private static let sessionStart = Data(#"{"hookEventName":"SessionStart","conversationId":"c"}"#.utf8)

    func testDefinitionIsOneGuardedSessionStartHandler() throws {
        let client = CommandDiscoveryClient.antigravity
        let home = URL(fileURLWithPath: "/synthetic/home")
        XCTAssertEqual(client.hooksURL(home: home).path, "/synthetic/home/.gemini/config/hooks.json")
        XCTAssertEqual(client.format, .antigravityMember)
        XCTAssertEqual(client.commandForm, .guarded)
        let definition = try client.definition(helper: Self.helper)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: definition) as? NSDictionary, [
            "askkey-discovery": ["SessionStart": [["type": "command", "command": Self.guarded, "timeout": 10]]],
        ] as NSDictionary)
        let text = String(decoding: definition, as: UTF8.self)
        for absent in ["PreToolUse", "PostToolUse", "decision", "matcher"] {
            XCTAssertFalse(text.contains(absent), absent)
        }
    }

    func testCreatesTheFileWhenMissing() throws {
        let harness = try Harness()
        let plan = try harness.configuration.preview()
        XCTAssertTrue(plan.changed)
        XCTAssertNil(plan.before)
        XCTAssertFalse(try harness.configuration.hasExpectedHook())
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.hooksURL.path), "preview writes nothing")

        try harness.configuration.apply(plan: plan)
        XCTAssertEqual(try harness.read(), plan.after)
        XCTAssertEqual(try harness.mode(harness.hooksURL), 0o600)
        XCTAssertEqual(try harness.mode(harness.hooksURL.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: harness.read()) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: harness.expected) as? NSDictionary)
        XCTAssertTrue(try harness.configuration.hasExpectedHook())

        let again = try harness.configuration.preview()
        XCTAssertFalse(again.changed)
        try harness.configuration.apply(plan: again)
        XCTAssertEqual(try harness.read(), plan.after)
    }

    func testMergesNextToOtherHooksAndKeepsEveryOtherByte() throws {
        let original = """
        {
            "lint-checker": {
                "PostToolUse": [
                    { "matcher": "run_command", "hooks": [ { "type": "command", "command": "./scripts/lint.sh" } ] }
                ]
            },
            "safety-gate": {"enabled": false, "note": "kept", "PreToolUse": [{"matcher": "run_command",
                "hooks": [{"command": "./scripts/safety-check.sh"}]}]}
        }

        """
        let harness = try Harness(existing: original, mode: 0o644)
        let plan = try harness.configuration.preview()
        XCTAssertEqual(plan.before, Data(original.utf8))
        try harness.configuration.apply(plan: plan)

        let after = try harness.read()
        XCTAssertEqual(try JSONCDocument(after, syntax: .json).removing(at: ["askkey-discovery"]), Data(original.utf8))
        let document = try JSONCDocument(after, syntax: .json)
        let before = try JSONCDocument(Data(original.utf8), syntax: .json)
        for name in ["lint-checker", "safety-gate"] {
            XCTAssertEqual(document.value(at: [name]), before.value(at: [name]), name)
        }
        XCTAssertEqual(try harness.mode(harness.hooksURL), 0o644)
        XCTAssertTrue(try harness.configuration.hasExpectedHook())
        XCTAssertEqual(try harness.backups().map { try Data(contentsOf: $0) }, [Data(original.utf8)])
    }

    func testOwnMemberIsOnlyVerifiedAndEnabledTrueIsTheDefault() throws {
        for enabled in [false, true] {
            var member = try Self.member()
            if enabled { member["enabled"] = true }
            let harness = try Harness(existing: Self.file(["user-hook": ["Stop": []], "askkey-discovery": member]))
            let plan = try harness.configuration.preview()
            XCTAssertFalse(plan.changed, "enabled: \(enabled)")
            XCTAssertTrue(try harness.configuration.hasExpectedHook())
            try harness.configuration.apply(plan: plan)
            XCTAssertEqual(try harness.read(), harness.original)
        }
    }

    func testCustomizedMemberIsReportedAndLeftAlone() throws {
        let handler: [String: Any] = ["type": "command", "command": Self.guarded, "timeout": 10]
        var disabled = try Self.member()
        disabled["enabled"] = false
        var plain = handler
        plain["command"] = "'/signed/Ask Key.app/Contents/Helpers/askkey' hook antigravity"
        var slower = handler
        slower["timeout"] = 30
        let variants: [(String, Any)] = [
            ("disabled", disabled),
            ("plain command", ["SessionStart": [plain]]),
            ("other timeout", ["SessionStart": [slower]]),
            ("extra event", ["SessionStart": [handler], "PreToolUse": [["matcher": "run_command", "hooks": [handler]]]]),
            ("second handler", ["SessionStart": [handler, ["command": "./other.sh"]]]),
            ("not an object", "askkey"),
        ]
        for (name, member) in variants {
            let harness = try Harness(existing: Self.file(["askkey-discovery": member]))
            XCTAssertThrowsError(try harness.configuration.preview(), name) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .customHookMismatch, name)
            }
            XCTAssertThrowsError(try harness.configuration.hasExpectedHook(), name)
            XCTAssertEqual(try harness.read(), harness.original, name)
        }
    }

    func testAnotherHookRunningAskKeysCommandIsReported() throws {
        let copies: [(String, String)] = [
            ("exact copy", Self.guarded),
            ("plain form", "'/Applications/Ask Key.app/Contents/Helpers/askkey' hook antigravity"),
        ]
        for (name, command) in copies {
            let harness = try Harness(existing: Self.file([
                "my-reminder": ["SessionStart": [["type": "command", "command": command]]],
            ]))
            XCTAssertThrowsError(try harness.configuration.preview(), name) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .multipleExpectedHooks, name)
            }
            XCTAssertEqual(try harness.read(), harness.original, name)
        }

        // A user script that happens to take the same words is not Ask Key's.
        let script = try Harness(existing: Self.file([
            "my-reminder": ["SessionStart": [["type": "command", "command": "./scripts/hook antigravity"]]],
        ]))
        try script.configuration.apply(plan: script.configuration.preview())
        XCTAssertTrue(try script.configuration.hasExpectedHook())
    }

    func testFileThatDoesNotParseOrLoadStopsSetup() throws {
        let unloadable: [String: Any] = ["lint": ["SessionStart": ["command": "./lint.sh"]]]
        let files = [
            ("comment", "// mine\n{}\n"), ("trailing comma", #"{"a": {},}"#),
            ("duplicate key", #"{"askkey-discovery": {}, "askkey-discovery": {}}"#),
            ("array root", "[]"), ("empty", ""),
            ("event not an array", #"{"lint":{"SessionStart":{"command":"./lint.sh"}}}"#),
            ("event not an array, next to Ask Key's member",
             Self.file(unloadable.merging(["askkey-discovery": try Self.member()]) { old, _ in old })),
        ]
        for (name, text) in files {
            let harness = try Harness(existing: text)
            XCTAssertThrowsError(try harness.configuration.preview(), name) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .invalidHooksFile, name)
            }
            XCTAssertThrowsError(try harness.configuration.hasExpectedHook(), name) {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .invalidHooksFile, name)
            }
            XCTAssertEqual(try harness.read(), harness.original, name)
        }
    }

    func testFileChangedAfterReviewIsNotOverwritten() throws {
        let harness = try Harness(existing: Self.file(["user-hook": ["Stop": []]]))
        let plan = try harness.configuration.preview()
        let other = Data(Self.file(["user-hook": ["Stop": []], "added-later": ["Stop": []]]).utf8)
        try other.write(to: harness.hooksURL)
        XCTAssertThrowsError(try harness.configuration.apply(plan: plan)) {
            XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .concurrentModification)
        }
        XCTAssertEqual(try harness.read(), other)
        XCTAssertEqual(try harness.backups(), [])
    }

    /// Both writer failures that leave the file off the planned snapshot
    /// name the files the writer kept, a backup only when it kept one.
    func testRestoreFailuresNameTheFilesTheWriterKept() throws {
        let harness = try Harness()
        let backup = harness.backupDirectory.appendingPathComponent("antigravity-hooks-synthetic.bak")
        let preserved = harness.hooksURL.deletingLastPathComponent()
            .appendingPathComponent(".askkey-antigravity-hooks-synthetic")
        let cases: [(ClientConfigFileWriter.Failure, backup: URL?, preserved: URL?)] = [
            (.failedKeepingBackup(.readbackFailed, backup: backup), backup, nil),
            (.failedKeepingBackup(.interveningWriter(preserved: preserved), backup: backup), backup, preserved),
            (.interveningWriter(preserved: preserved), nil, preserved),
            (.restoreFailed, nil, nil),
        ]
        for (failure, backup, preserved) in cases {
            XCTAssertThrowsError(try harness.configuration.antigravityWriterCall { () throws -> Void in throw failure },
                                 "\(failure)") {
                XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError,
                               .rollbackIncomplete(file: harness.hooksURL, backup: backup, preserved: preserved),
                               "\(failure)")
            }
        }
        // A write that failed with the file back at the planned snapshot keeps nothing.
        XCTAssertThrowsError(try harness.configuration.antigravityWriterCall { () throws -> Void in
            throw ClientConfigFileWriter.Failure.readbackFailed
        }) { XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .writeFailed) }
    }

    func testUnsafeFileIsRefused() throws {
        let writable = try Harness(existing: "{}", mode: 0o664)
        XCTAssertThrowsError(try writable.configuration.preview()) {
            XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .unsafeHooksFile)
        }
        let linked = try Harness()
        let target = linked.root.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createDirectory(at: linked.hooksURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked.hooksURL, withDestinationURL: target)
        XCTAssertThrowsError(try linked.configuration.preview()) {
            XCTAssertEqual($0 as? CommandDiscoveryHookConfigurationError, .unsafeHooksFile)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("{}".utf8))
    }

    func testHelperProbeRequiresAntigravity() throws {
        let harness = try Harness()
        XCTAssertNoThrow(try CommandDiscoveryClient.antigravity.verifyHelper(harness.shippedHelper(),
                                                                             workingDirectory: harness.root))
        let old = try harness.script("old-helper", #"printf '%s\n' '{"protocolVersion":1,"clients":["cursor"]}'"#)
        XCTAssertThrowsError(try CommandDiscoveryClient.antigravity.verifyHelper(old, workingDirectory: harness.root)) {
            XCTAssertEqual($0 as? CommandDiscoveryIntegrationError, .helperUnsupported)
        }
    }

    func testGuardedCommandWithMissingRejectingAndShippedHelper() throws {
        let harness = try Harness()
        func run(_ helper: URL) throws -> (status: Int32, stdout: Data) {
            let root = try JSONSerialization.jsonObject(
                with: CommandDiscoveryClient.antigravity.definition(helper: helper)) as? [String: Any]
            let member = try XCTUnwrap(root?["askkey-discovery"] as? [String: Any])
            let handler = try XCTUnwrap((member["SessionStart"] as? [[String: Any]])?.first)
            return try harness.shell(XCTUnwrap(handler["command"] as? String), input: Self.sessionStart)
        }
        let missing = try run(harness.root.appendingPathComponent("Ask Key's/askkey"))
        XCTAssertEqual(missing.status, 0)
        XCTAssertEqual(missing.stdout, Data())

        let rejecting = try run(harness.script("Ask Key's helper", "echo 'Usage: askkey' >&2\nexit 1"))
        XCTAssertEqual(rejecting.status, 0)
        XCTAssertEqual(rejecting.stdout, Data())

        let shipped = try run(harness.shippedHelper())
        XCTAssertEqual(shipped.status, 0)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: shipped.stdout) as? [String: Any])
        let steps = try XCTUnwrap(result["injectSteps"] as? [[String: Any]])
        let message = (steps.first?["systemMessage"] as? [String: Any])?["systemMessage"] as? String
        XCTAssertTrue(message?.contains("list_credentials") == true, "\(result)")
    }

    // MARK: Helpers

    private static func member() throws -> [String: Any] {
        let root = try JSONSerialization.jsonObject(
            with: CommandDiscoveryClient.antigravity.definition(helper: helper)) as? [String: Any]
        return try XCTUnwrap(root?["askkey-discovery"] as? [String: Any])
    }

    private static func file(_ root: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private final class Harness {
        let root: URL
        let hooksURL: URL
        let backupDirectory: URL
        let expected: Data
        let original: Data
        let configuration: CommandDiscoveryHookConfiguration

        init(existing: String? = nil, mode: Int = 0o600) throws {
            root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
                .appendingPathComponent("askkey-antigravity-hooks-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let home = root.appendingPathComponent("home", isDirectory: true)
            hooksURL = CommandDiscoveryClient.antigravity.hooksURL(home: home)
            backupDirectory = root.appendingPathComponent("support/backups", isDirectory: true)
            expected = try CommandDiscoveryClient.antigravity.definition(helper: AntigravityDiscoveryHookConfigurationTests.helper)
            configuration = try CommandDiscoveryClient.antigravity.configuration(
                home: home, helper: AntigravityDiscoveryHookConfigurationTests.helper, backupDirectory: backupDirectory)
            original = Data((existing ?? "").utf8)
            guard existing != nil else { return }
            try FileManager.default.createDirectory(at: hooksURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try original.write(to: hooksURL)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: hooksURL.path)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func read() throws -> Data { try Data(contentsOf: hooksURL) }

        func mode(_ url: URL) throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }

        func backups() throws -> [URL] {
            guard FileManager.default.fileExists(atPath: backupDirectory.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
                .filter { !$0.lastPathComponent.hasPrefix(".") }
        }

        func script(_ name: String, _ body: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        /// The built helper, copied below a directory whose name needs quoting.
        func shippedHelper() throws -> URL {
            let directory = root.appendingPathComponent("Ask Key's.app", isDirectory: true)
            let helper = directory.appendingPathComponent("askkey")
            if !FileManager.default.fileExists(atPath: helper.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try FileManager.default.copyItem(
                    at: Bundle(for: AntigravityDiscoveryHookConfigurationTests.self).bundleURL
                        .deletingLastPathComponent().appendingPathComponent("askkey"),
                    to: helper
                )
            }
            return helper
        }

        /// Runs hook text the way agy does, through `/bin/sh -c`, with the
        /// event on stdin from a file and a private debug run directory.
        func shell(_ command: String, input: Data) throws -> (status: Int32, stdout: Data) {
            let inputFile = root.appendingPathComponent("event-\(UUID().uuidString).json")
            try input.write(to: inputFile)
            let stdin = try FileHandle(forReadingFrom: inputFile)
            defer { try? stdin.close() }
            let run = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = ProcessInfo.processInfo.environment
                .filter { !$0.key.hasPrefix("ASKKEY_") }
                .merging(["ASKKEY_DEBUG_RUN_DIRECTORY": run.path]) { _, fixture in fixture }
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
}
