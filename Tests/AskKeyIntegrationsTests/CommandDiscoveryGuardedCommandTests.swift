import Foundation
import XCTest
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

final class CommandDiscoveryGuardedCommandTests: XCTestCase {
    private let payload = Data(#"{"sessionId":"synthetic-session","toolName":"bash"}"#.utf8)

    func testGuardedTextMatchesTheADRAndEscapesQuotes() {
        let official = URL(fileURLWithPath: "/Applications/Ask Key.app/Contents/Helpers/askkey")
        XCTAssertEqual(
            CommandDiscoveryClient.hookCommand(helper: official, selector: "copilot", form: .guarded),
            "test -x '/Applications/Ask Key.app/Contents/Helpers/askkey' || exit 0; "
                + "'/Applications/Ask Key.app/Contents/Helpers/askkey' hook copilot || exit 0"
        )
        let quoted = URL(fileURLWithPath: "/synthetic/Ask Key's/askkey")
        XCTAssertEqual(
            CommandDiscoveryClient.hookCommand(helper: quoted, selector: "antigravity", form: .guarded),
            #"test -x '/synthetic/Ask Key'\''s/askkey' || exit 0; '/synthetic/Ask Key'\''s/askkey' hook antigravity || exit 0"#
        )
        XCTAssertEqual(CommandDiscoveryClient.hookCommand(helper: quoted, selector: "cursor", form: .plain),
                       #"'/synthetic/Ask Key'\''s/askkey' hook cursor"#)
    }

    func testExistingClientsKeepTheirPlainCommandText() throws {
        let helper = URL(fileURLWithPath: "/synthetic/Ask Key's.app/Contents/Helpers/askkey")
        for client in [CommandDiscoveryClient.cursor, .grok, .claude] {
            XCTAssertEqual(client.commandForm, .plain)
            let root = try JSONSerialization.jsonObject(with: client.definition(helper: helper))
            let commands = Set(Self.commands(in: root))
            XCTAssertEqual(commands, [#"'/synthetic/Ask Key'\''s.app/Contents/Helpers/askkey' hook "# + client.rawValue],
                           client.rawValue)
        }
    }

    func testMissingOrNonExecutableHelperGivesTheNeutralResult() throws {
        let root = try temporaryDirectory()
        let missing = root.appendingPathComponent("Ask Key's/askkey")
        XCTAssertEqual(try runGuard(helper: missing), .init(status: 0, stdout: Data(), stderr: Data()))

        let notExecutable = try script(in: root, named: "plain-file", body: "echo must-not-run", mode: 0o644)
        XCTAssertEqual(try runGuard(helper: notExecutable), .init(status: 0, stdout: Data(), stderr: Data()))
    }

    func testHelperThatFailsWithAUsageErrorGivesTheNeutralResult() throws {
        let root = try temporaryDirectory()
        let rejecting = try script(in: root, named: "Ask Key's helper",
                                   body: "echo 'Usage: askkey health | version' >&2\nexit 1")
        let result = try runGuard(helper: rejecting)
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "Usage: askkey health | version\n")

        let crashing = try script(in: root, named: "crashing", body: "kill -9 $$")
        XCTAssertEqual(try runGuard(helper: crashing).status, 0)
    }

    func testDenyResultAndEventInputPassThroughUnchanged() throws {
        let root = try temporaryDirectory()
        let deny = #"{"permissionDecision":"deny","permissionDecisionReason":"synthetic reminder"}"#
        let helper = try script(in: root, named: "Ask Key's helper", body: """
        cat > "$(dirname "$0")/stdin-copy"
        printf '%s\\n' "$*" > "$(dirname "$0")/arguments"
        printf '%s\\n' '\(deny)'
        """)
        let result = try runGuard(helper: helper, selector: "copilot")
        XCTAssertEqual(result, .init(status: 0, stdout: Data((deny + "\n").utf8), stderr: Data()))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("stdin-copy")), payload)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8),
                       "hook copilot\n")
    }

    func testShippedHelperThroughTheGuard() throws {
        let root = try temporaryDirectory()
        let directory = root.appendingPathComponent("Ask Key's", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let helper = directory.appendingPathComponent("askkey")
        try FileManager.default.copyItem(
            at: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("askkey"),
            to: helper
        )
        // A helper without the selector, as after a downgrade, rejects it.
        let unknown = try runGuard(helper: helper, selector: "zzunsupported", root: root)
        XCTAssertEqual(unknown.status, 0)
        XCTAssertTrue(unknown.stdout.isEmpty)
        XCTAssertTrue(String(decoding: unknown.stderr, as: UTF8.self).hasPrefix("Usage:"))

        // A real deny passes through byte for byte, exactly as the plain command prints it.
        let ssh = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse", "session_id": "synthetic-session", "tool_name": "Bash",
            "tool_use_id": "synthetic-call", "tool_input": ["command": "ssh example.invalid uptime"],
        ])
        let guarded = try runGuard(helper: helper, selector: "claude", input: ssh, root: try temporaryDirectory())
        let plain = try run(CommandDiscoveryClient.hookCommand(helper: helper, selector: "claude", form: .plain),
                            input: ssh, root: try temporaryDirectory())
        XCTAssertEqual(guarded.status, 0)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: guarded.stdout) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: plain.stdout) as? NSDictionary)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: guarded.stdout) as? [String: Any])
        XCTAssertEqual((response["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String, "deny")
    }

    // MARK: Helpers

    private struct Result: Equatable {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    private static func commands(in value: Any) -> [String] {
        if let object = value as? [String: Any] {
            return object.flatMap { key, child in
                key == "command" ? [child as? String ?? ""] : commands(in: child)
            }
        }
        if let array = value as? [Any] { return array.flatMap(commands(in:)) }
        return []
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("askkey-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try physicalTestDirectory(directory)
    }

    private func script(in directory: URL, named name: String, body: String, mode: Int = 0o700) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func runGuard(helper: URL, selector: String = "copilot", input: Data? = nil,
                          root: URL? = nil) throws -> Result {
        try run(CommandDiscoveryClient.hookCommand(helper: helper, selector: selector, form: .guarded),
                input: input ?? payload, root: root ?? temporaryDirectory())
    }

    /// Runs hook text the way clients do, through `/bin/sh -c`, with the
    /// event on stdin and a private debug run directory for turn state.
    private func run(_ command: String, input: Data, root: URL) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("ASKKEY_") }
            .merging(["ASKKEY_DEBUG_RUN_DIRECTORY": root.path]) { _, fixture in fixture }
        // A file, not a pipe: the guard may exit without reading its input.
        let inputFile = root.appendingPathComponent("event-\(UUID().uuidString).json")
        try input.write(to: inputFile)
        let stdin = try FileHandle(forReadingFrom: inputFile)
        defer { try? stdin.close() }
        let stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let error = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, stdout: output, stderr: error)
    }
}
