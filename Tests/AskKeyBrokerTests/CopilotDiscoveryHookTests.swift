import Foundation
import XCTest
@testable import AskKeyBroker

/// `askkey hook copilot` with synthetic payloads in the shape Copilot CLI
/// 1.0.122 sends to camelCase command hooks (ADR 0016).
final class CopilotDiscoveryHookTests: XCTestCase {
    func testMultilinePromptAndToolEnvelopesAreReadThroughEOF() throws {
        let fixture = try Fixture()
        let prompt = try JSONSerialization.data(withJSONObject: fixture.prompt(), options: [.prettyPrinted])
        XCTAssertTrue(try fixture.call(prompt).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.stateURL.path))
        var shell = try JSONSerialization.data(withJSONObject: fixture.tool(), options: [.prettyPrinted])
        shell.append(10)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.call(shell)) as? [String: Any])
        XCTAssertEqual(Set(response.keys), ["permissionDecision", "permissionDecisionReason"])
        XCTAssertEqual(response["permissionDecision"] as? String, "deny")
        XCTAssertTrue((response["permissionDecisionReason"] as? String ?? "").contains("list_credentials"))
    }

    func testSSHIsDeniedWithoutExecutingInputAndOnlyHashesAreStored() throws {
        let fixture = try Fixture()
        try fixture.send(fixture.prompt())
        let marker = fixture.root.appendingPathComponent("must-not-exist")
        XCTAssertTrue(try fixture.denied(command: "ssh example.invalid uptime; touch '\(marker.path)'"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let stored = try String(contentsOf: fixture.stateURL, encoding: .utf8)
        XCTAssertFalse(stored.contains("synthetic-session"))
        XCTAssertFalse(stored.contains("example.invalid"))
    }

    func testFinishedCatalogCallSettlesTheTurnUntilTheNextPrompt() throws {
        for finish in [Fixture.Finish.success, .failure] {
            let fixture = try Fixture()
            try fixture.send(fixture.prompt())
            XCTAssertTrue(try fixture.denied())
            try fixture.send(fixture.tool(Fixture.catalog, call: "lookup", arguments: [:]))
            XCTAssertTrue(try fixture.denied(), "Scheduling discovery does not settle it")
            try fixture.send(fixture.tool(Fixture.catalog, call: "lookup", arguments: [:], finish: finish))
            XCTAssertFalse(try fixture.denied())
            try fixture.send(fixture.prompt())
            XCTAssertTrue(try fixture.denied(), "The next prompt starts a fresh turn")
        }
    }

    /// Copilot also fires `userPromptSubmitted` for a message sent while the
    /// agent is working, and a tool's callback always arrives before the agent
    /// stops. A catalog callback that follows a newer prompt therefore belongs
    /// to work still in progress. Recorded behavior: it settles the newer turn.
    func testLateCatalogCallbackAfterTheNextPromptSettlesTheNewerTurn() throws {
        let fixture = try Fixture()
        try fixture.send(fixture.prompt())
        try fixture.send(fixture.tool(Fixture.catalog, call: "earlier", arguments: [:]))
        try fixture.send(fixture.prompt("A message sent while the agent works"))
        XCTAssertTrue(try fixture.denied(), "The earlier call has not finished")
        try fixture.send(fixture.tool(Fixture.catalog, call: "earlier", arguments: [:], finish: .success))
        XCTAssertFalse(try fixture.denied())
        try fixture.send(fixture.prompt())
        XCTAssertTrue(try fixture.denied())
    }

    func testCallbackSettlesWithoutARecordedStartOrCallIDButOnlyInItsSession() throws {
        let fixture = try Fixture()
        try fixture.send(fixture.prompt())
        try fixture.send(fixture.tool(Fixture.catalog, call: "other-session-call", arguments: [:],
                                      finish: .success, session: "other-session"))
        XCTAssertTrue(try fixture.denied(), "Another session's catalog call cannot settle this one")
        try fixture.send(fixture.tool(Fixture.catalog, call: "start-not-recorded", arguments: [:], finish: .success))
        XCTAssertFalse(try fixture.denied())

        try fixture.send(fixture.prompt())
        var older = fixture.tool(Fixture.catalog, arguments: [:], finish: .failure)
        older.removeValue(forKey: "toolCallId")
        try fixture.send(older)
        XCTAssertFalse(try fixture.denied(), "Older runtimes send no toolCallId")
    }

    func testToolArgumentsSentAsAJSONStringAreDecoded() throws {
        let fixture = try Fixture()
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: ["command": Fixture.ssh]), as: UTF8.self)
        let response = try fixture.send(fixture.tool(arguments: encoded))
        XCTAssertEqual(response["permissionDecision"] as? String, "deny")
        XCTAssertTrue(try fixture.send(fixture.tool(arguments: "not json")).isEmpty)
    }

    func testNoProgressReleasesMissingCatalogAndLostCallback() throws {
        for pending in [false, true] {
            let fixture = try Fixture()
            try fixture.send(fixture.prompt())
            XCTAssertTrue(try fixture.denied())
            if pending { try fixture.send(fixture.tool(Fixture.catalog, call: "lost", arguments: [:])) }
            var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.stateURL)) as? [String: Any])
            var turns = try XCTUnwrap(state["turns"] as? [String: [String: Any]])
            for key in turns.keys { turns[key]?["touched"] = Date().timeIntervalSince1970 - 31 }
            state["turns"] = turns
            try JSONSerialization.data(withJSONObject: state).write(to: fixture.stateURL)
            XCTAssertFalse(try fixture.denied())
        }
    }

    func testUnrelatedToolsCommandsAndCallbacksGiveNoOutputOrState() throws {
        let fixture = try Fixture()
        for tool in ["view", "powershell", "Bash", "run_terminal_command", "askkey-run",
                     "askkey__list_credentials", "mcp__askkey__list_credentials", "other-list_credentials"] {
            XCTAssertTrue(try fixture.send(fixture.tool(tool)).isEmpty, tool)
        }
        for command in ["ls", "ssh -V", "ssh -G example.invalid", "echo ssh example.invalid"] {
            XCTAssertTrue(try fixture.send(fixture.tool(arguments: ["command": command])).isEmpty, command)
        }
        XCTAssertTrue(try fixture.send(fixture.tool(finish: .success)).isEmpty)
        XCTAssertTrue(try fixture.send(fixture.tool(finish: .failure)).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.stateURL.path))
    }

    func testForeignAndMalformedEnvelopesGiveTheNeutralResultAndLeaveStateUntouched() throws {
        let fixture = try Fixture()
        for raw in ["", "{", "[]", "null", "{}", "\"text\""] {
            XCTAssertTrue(try fixture.call(Data(raw.utf8)).isEmpty, raw)
        }
        let shell = fixture.tool()
        var foreign: [[String: Any]] = []
        for key in ["sessionId", "timestamp", "cwd", "toolName", "toolArgs"] {
            var event = shell
            event.removeValue(forKey: key)
            foreign.append(event)
        }
        let replacements: [(String, Any)] = [
            ("sessionId", ""), ("sessionId", 42), ("timestamp", "2026-12-08T00:00:00.000Z"), ("timestamp", true),
            ("cwd", 42), ("toolName", 42), ("toolCallId", ""), ("toolCallId", 42), ("toolResult", "{}"),
            ("error", ["message": "synthetic"]), ("prompt", "synthetic prompt"),
            ("hookEventName", "pre_tool_use"), ("hook_event_name", "PreToolUse"),
        ]
        for (key, value) in replacements { foreign.append(shell.merging([key: value]) { _, new in new }) }
        foreign.append(fixture.tool(finish: .success).merging(["error": "synthetic"]) { _, new in new })
        foreign.append(fixture.prompt().merging(["transformedPrompt": "synthetic"]) { _, new in new })
        foreign.append(fixture.prompt().merging(["hookEventName": "user_prompt_submit"]) { _, new in new })
        foreign.append(fixture.prompt().filter { $0.key != "prompt" }.merging(["source": "new"]) { _, new in new })
        // preMcpToolCall carries the MCP request, not `toolArgs`.
        foreign.append(fixture.prompt().filter { $0.key != "prompt" }.merging([
            "toolCallId": "mcp", "serverName": "askkey", "toolName": "list_credentials", "arguments": [:],
        ]) { _, new in new })
        // Copilot's Claude-style payloads, sent for PascalCase event keys.
        let claudeStyle: [String: Any] = ["session_id": "synthetic-session", "timestamp": "2026-12-08T00:00:00.000Z",
                                          "cwd": HookEnvelopeRecordings.workspace]
        foreign.append(claudeStyle.merging(["hook_event_name": "UserPromptSubmit", "prompt": "synthetic"]) { _, new in new })
        foreign.append(claudeStyle.merging(["hook_event_name": "PreToolUse", "tool_use_id": "ssh", "tool_name": "Bash",
                                            "tool_input": ["command": Fixture.ssh]]) { _, new in new })
        foreign += HookEnvelopeRecordings.grok.payloads.map { $0.event }

        for event in foreign { XCTAssertTrue(try fixture.send(event).isEmpty, "\(event)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.stateURL.path))

        try fixture.send(fixture.prompt())
        XCTAssertTrue(try fixture.denied())
        let before = try Data(contentsOf: fixture.stateURL)
        for event in foreign { try fixture.send(event) }
        XCTAssertEqual(try Data(contentsOf: fixture.stateURL), before)
    }

    /// Copilot sends a shell command's whole output in `postToolUse`. An
    /// oversized document is read to EOF, so the writer never gets a broken
    /// pipe (`call` fails on EPIPE), and gets the neutral result.
    func testOversizedDocumentIsDrainedAndGivesNoOutputWithoutCreatingState() throws {
        let fixture = try Fixture()
        let output = String(repeating: "x", count: 8 * BrokerLimits.maximumFrameBytes)
        let event = fixture.tool(finish: .success).merging([
            "toolResult": ["resultType": "success", "textResultForLlm": output],
        ]) { _, new in new }
        XCTAssertTrue(try fixture.call(JSONSerialization.data(withJSONObject: event)).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.stateURL.path))
    }

    /// Today's behavior: a catalog callback with `toolArgs: null` settles the
    /// turn, and one without `toolArgs` is not Copilot's envelope.
    func testCatalogCallbackWithNullToolArgumentsSettlesAndWithoutThemDoesNot() throws {
        let fixture = try Fixture()
        try fixture.send(fixture.prompt())
        var missing = fixture.tool(Fixture.catalog, finish: .success)
        missing.removeValue(forKey: "toolArgs")
        XCTAssertTrue(try fixture.send(missing).isEmpty)
        XCTAssertTrue(try fixture.denied())
        XCTAssertTrue(try fixture.send(fixture.tool(Fixture.catalog, arguments: NSNull(), finish: .success)).isEmpty)
        XCTAssertFalse(try fixture.denied())
    }

    func testUnsafeStateGivesNoOutputWithoutChangingSymlinkTarget() throws {
        let fixture = try Fixture()
        let target = fixture.root.appendingPathComponent("keep.txt")
        let original = Data("synthetic untouched value".utf8)
        try original.write(to: target)
        try FileManager.default.createDirectory(at: fixture.stateURL.deletingLastPathComponent(),
            withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: fixture.stateURL, withDestinationURL: target)
        try fixture.send(fixture.prompt())
        XCTAssertFalse(try fixture.denied())
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    private final class Fixture {
        enum Finish { case success, failure }
        static let catalog = "askkey-list_credentials"
        static let ssh = HookEnvelopeRecordings.ssh
        let root: URL
        var stateURL: URL { root.appendingPathComponent("credential-discovery/state.json") }

        init() throws {
            let candidate = FileManager.default.temporaryDirectory
                .appendingPathComponent("askkey-copilot-hook-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            root = try physicalTestDirectory(candidate)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func prompt(_ text: String = "synthetic prompt", session: String = "synthetic-session") -> [String: Any] {
            ["sessionId": session, "timestamp": 1_796_000_000_000, "cwd": HookEnvelopeRecordings.workspace, "prompt": text]
        }

        func tool(_ name: String = "bash", call: String = "synthetic-call", arguments: Any = ["command": ssh],
                  finish: Finish? = nil, session: String = "synthetic-session") -> [String: Any] {
            var event: [String: Any] = ["sessionId": session, "timestamp": 1_796_000_000_100,
                                        "cwd": HookEnvelopeRecordings.workspace, "toolCallId": call,
                                        "toolName": name, "toolArgs": arguments]
            switch finish {
            case .success?: event["toolResult"] = ["resultType": "success", "textResultForLlm": "{}"]
            case .failure?: event["error"] = "synthetic failure"
            case nil: break
            }
            return event
        }

        @discardableResult
        func send(_ event: [String: Any]) throws -> [String: Any] {
            let data = try call(JSONSerialization.data(withJSONObject: event))
            if data.isEmpty { return [:] }
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertFalse(response.isEmpty, "The neutral Copilot result is empty output")
            return response
        }

        func denied(command: String = ssh) throws -> Bool {
            try send(tool(arguments: ["command": command]))["permissionDecision"] as? String == "deny"
        }

        func call(_ data: Data) throws -> Data {
            let process = Process()
            process.executableURL = Bundle(for: CopilotDiscoveryHookTests.self).bundleURL
                .deletingLastPathComponent().appendingPathComponent("askkey")
            process.arguments = ["hook", "copilot"]
            let environment = helperTestEnvironment(overrides: ["ASKKEY_DEBUG_RUN_DIRECTORY": root.path])
            _ = try DebugRunDirectory.resolve(environment: environment, homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
            process.environment = environment
            let input = Pipe(), output = Pipe(), error = Pipe()
            process.standardInput = input; process.standardOutput = output; process.standardError = error
            let exited = XCTestExpectation(description: "Copilot hook exited")
            process.terminationHandler = { _ in exited.fulfill() }
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            // Report a helper that stops reading early as EPIPE, not SIGPIPE.
            XCTAssertEqual(fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1), 0)
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            XCTAssertEqual(XCTWaiter.wait(for: [exited], timeout: 3), .completed)
            guard !process.isRunning else { throw CocoaError(.executableRuntimeMismatch) }
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertTrue(error.fileHandleForReading.readDataToEndOfFile().isEmpty)
            return output.fileHandleForReading.readDataToEndOfFile()
        }
    }
}
