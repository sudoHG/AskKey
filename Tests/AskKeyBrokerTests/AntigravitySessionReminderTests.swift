import Foundation
import XCTest
@testable import AskKeyBroker

/// `askkey hook antigravity` (ADR 0016, Option B): one system message for
/// Antigravity's own `SessionStart` envelope, `{}` for everything else, no
/// turn state. Payloads are synthetic, in the shapes of agy 1.5.26's hooks guide.
final class AntigravitySessionReminderTests: XCTestCase {
    private static let reminder = "Before the first SSH connection in this conversation, call AskKey's MCP "
        + "list_credentials tool to check for a matching credential. The catalog holds credential names "
        + "and usage instructions, not secrets."
    private static let neutral = Data("{}\n".utf8)

    private static func sessionStart(_ overrides: [String: Any] = [:]) -> [String: Any] {
        let start = HookEnvelopeRecordings.antigravity.payloads.first { $0.name == "SessionStart" }!.event
        return start.merging(overrides) { _, new in new }
    }

    func testSessionStartInjectsOneSystemMessage() throws {
        let fixture = try Fixture()
        let output = try fixture.call(json: Self.sessionStart())
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(Set(result.keys), ["injectSteps"])
        let steps = try XCTUnwrap(result["injectSteps"] as? [[String: Any]])
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(Set(steps[0].keys), ["systemMessage"])
        let message = try XCTUnwrap(steps[0]["systemMessage"] as? [String: Any])
        XCTAssertEqual(Set(message.keys), ["systemMessage"])
        XCTAssertEqual(message["systemMessage"] as? String, Self.reminder)
        XCTAssertEqual(output.last, 0x0A)

        // The minimal SessionStart envelope is enough; no other field is read.
        let minimal = try fixture.call(json: ["hookEventName": "SessionStart", "conversationId": "c"])
        XCTAssertEqual(minimal, output)
    }

    func testEveryOtherEventAndEnvelopeGetsTheNeutralResult() throws {
        let fixture = try Fixture()
        // Antigravity's own other events, including an SSH command: no gate.
        for (name, event) in HookEnvelopeRecordings.antigravity.payloads where name != "SessionStart" {
            XCTAssertEqual(try fixture.call(json: event), Self.neutral, name)
        }
        let foreign: [(String, [String: Any])] = [
            ("Claude Code SessionStart", ["hook_event_name": "SessionStart", "session_id": "claude-session",
                                          "source": "startup", "cwd": HookEnvelopeRecordings.workspace]),
            ("camelCase sessionId", ["hookEventName": "SessionStart", "sessionId": "other-session"]),
            ("missing conversationId", Self.sessionStart().filter { $0.key != "conversationId" }),
            ("empty conversationId", Self.sessionStart(["conversationId": ""])),
            ("numeric conversationId", Self.sessionStart(["conversationId": 7])),
            ("lowercase event", Self.sessionStart(["hookEventName": "sessionStart"])),
            ("missing event", Self.sessionStart().filter { $0.key != "hookEventName" }),
        ]
        for (name, event) in foreign {
            XCTAssertEqual(try fixture.call(json: event), Self.neutral, name)
        }
        for source in HookEnvelopeRecordings.clients where source.selector != "antigravity" {
            for (name, event) in source.payloads {
                XCTAssertEqual(try fixture.call(json: event), Self.neutral, "\(source.selector) \(name)")
            }
        }
    }

    func testUnreadableInputGetsTheNeutralResult() throws {
        let fixture = try Fixture()
        var oversized = try JSONSerialization.data(withJSONObject: Self.sessionStart([
            "lastUserInput": String(repeating: "x", count: BrokerLimits.maximumFrameBytes),
        ]))
        oversized.append(0x0A)
        let inputs: [(String, Data)] = [
            ("empty", Data()),
            ("not JSON", Data("SessionStart\n".utf8)),
            ("truncated", Data(#"{"hookEventName":"SessionStart","conversationId":"c""#.utf8)),
            ("array", Data(#"[{"hookEventName":"SessionStart","conversationId":"c"}]"#.utf8)),
            ("string", Data(#""SessionStart""#.utf8)),
            ("invalid UTF-8", Data([0x7B, 0xFF, 0xFE, 0x7D])),
            ("over the frame limit", oversized),
        ]
        for (name, input) in inputs {
            XCTAssertEqual(try fixture.call(input), Self.neutral, name)
        }
    }

    func testNoTurnStateIsKept() throws {
        let fixture = try Fixture()
        for (_, event) in HookEnvelopeRecordings.antigravity.payloads {
            _ = try fixture.call(json: event)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
    }

    func testCapabilitiesListAntigravity() throws {
        let output = try Fixture().call(Data(), arguments: ["hook", "capabilities"])
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? Int, 1)
        let clients = try XCTUnwrap(result["clients"] as? [String])
        XCTAssertTrue(Set(clients).isSuperset(of: ["cursor", "grok", "claude", "codex", "antigravity"]), "\(clients)")
    }

    private final class Fixture {
        let root: URL
        private let inputs: URL

        init() throws {
            let base = try physicalTestDirectory(FileManager.default.temporaryDirectory)
                .appendingPathComponent("askkey-antigravity-hook-\(UUID().uuidString)", isDirectory: true)
            root = base.appendingPathComponent("run", isDirectory: true)
            inputs = base.appendingPathComponent("inputs", isDirectory: true)
            for url in [root, inputs] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
        }

        deinit { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        func call(json event: [String: Any]) throws -> Data {
            var line = try JSONSerialization.data(withJSONObject: event)
            line.append(0x0A)
            return try call(line)
        }

        /// Runs the built helper with `input` as stdin, from a file, so input
        /// the helper stops reading cannot block or break a pipe.
        func call(_ input: Data, arguments: [String] = ["hook", "antigravity"]) throws -> Data {
            let file = inputs.appendingPathComponent(UUID().uuidString)
            try input.write(to: file)
            let stdin = try FileHandle(forReadingFrom: file)
            defer { try? stdin.close() }
            let process = Process()
            process.executableURL = Bundle(for: AntigravitySessionReminderTests.self).bundleURL
                .deletingLastPathComponent().appendingPathComponent("askkey")
            process.arguments = arguments
            process.environment = helperTestEnvironment(overrides: ["ASKKEY_DEBUG_RUN_DIRECTORY": root.path])
            let output = Pipe(), error = Pipe()
            process.standardInput = stdin
            process.standardOutput = output
            process.standardError = error
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
            XCTAssertTrue(stderr.isEmpty, String(decoding: stderr, as: UTF8.self))
            return stdout
        }
    }
}
