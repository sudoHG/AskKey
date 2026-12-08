import Foundation
import XCTest
@testable import AskKeyBroker

/// Every shipped parser receives every other supported client's recorded
/// payloads, as when a client imports another client's hook definition. A
/// foreign event must get the parser's neutral result and leave its turn
/// state untouched (ADR 0016).
final class CrossEnvelopeHookTests: XCTestCase {
    func testEveryParserIgnoresEveryOtherClientsEnvelope() throws {
        var accepted: [String] = []
        for parser in HookEnvelopeRecordings.clients {
            let fixture = try Fixture()
            if let seed = parser.seed {
                _ = try fixture.call(parser.selector, seed)
                XCTAssertNotNil(try fixture.state(), "\(parser.selector)'s own event must create turn state")
            }
            var state = try fixture.state()
            for source in HookEnvelopeRecordings.clients where source.selector != parser.selector {
                for (name, event) in source.payloads {
                    let output = try fixture.call(parser.selector, event)
                    let after = try fixture.state()
                    if output != parser.neutralOutput || after != state {
                        accepted.append("\(parser.selector) <- \(source.selector) \(name)")
                    }
                    state = after
                }
            }
        }
        XCTAssertEqual(accepted, HookEnvelopeRecordings.knownForeignAcceptance)
    }

    func testForeignEnvelopesCreateNoTurnState() throws {
        for parser in HookEnvelopeRecordings.clients {
            let fixture = try Fixture()
            for source in HookEnvelopeRecordings.clients where source.selector != parser.selector {
                for (name, event) in source.payloads
                    where !HookEnvelopeRecordings.knownForeignAcceptance
                        .contains("\(parser.selector) <- \(source.selector) \(name)") {
                    XCTAssertEqual(try fixture.call(parser.selector, event), parser.neutralOutput,
                                   "\(parser.selector) <- \(source.selector) \(name)")
                }
            }
            XCTAssertNil(try fixture.state(), "\(parser.selector) created state from a foreign envelope")
        }
    }

    func testEachClientsOwnSSHRecordingIsDeniedByItsParser() throws {
        // A client without turn state has no gate to deny with.
        for client in HookEnvelopeRecordings.clients where client.seed != nil {
            let ssh = try XCTUnwrap(client.payloads.first { $0.name.hasSuffix(" ssh") }, client.selector)
            let output = try Fixture().call(client.selector, ssh.event)
            XCTAssertNotEqual(output, client.neutralOutput, "\(client.selector) \(ssh.name)")
            XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("deny"), client.selector)
        }
    }

    private final class Fixture {
        let root: URL
        var stateURL: URL { root.appendingPathComponent("credential-discovery/state.json") }

        init() throws {
            let candidate = FileManager.default.temporaryDirectory
                .appendingPathComponent("askkey-envelopes-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            root = try physicalTestDirectory(candidate)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// The decoded turn state, or nil before any parser has stored one.
        func state() throws -> NSDictionary? {
            guard FileManager.default.fileExists(atPath: stateURL.path) else { return nil }
            return try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? NSDictionary
        }

        func call(_ selector: String, _ event: [String: Any]) throws -> Data {
            let process = Process()
            process.executableURL = Bundle(for: CrossEnvelopeHookTests.self).bundleURL
                .deletingLastPathComponent().appendingPathComponent("askkey")
            process.arguments = ["hook", selector]
            process.environment = helperTestEnvironment(overrides: ["ASKKEY_DEBUG_RUN_DIRECTORY": root.path])
            let input = Pipe(), output = Pipe(), error = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = error
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            // One line ends the event for line readers and EOF ends it for
            // document readers, so every parser reads the same bytes.
            var line = try JSONSerialization.data(withJSONObject: event)
            line.append(0x0A)
            try input.fileHandleForWriting.write(contentsOf: line)
            try input.fileHandleForWriting.close()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "hook \(selector)")
            XCTAssertTrue(stderr.isEmpty, "hook \(selector): \(String(decoding: stderr, as: UTF8.self))")
            return stdout
        }
    }
}
