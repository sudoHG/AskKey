import Darwin
import Foundation
import XCTest
@testable import AskKeyBroker

final class BrokerSocketBlockedConnectionTests: HelperMCPTestCase {
    func testOnlyPermissionRefusalsAreReportedAsBlocked() {
        XCTAssertEqual(BrokerSocketError.connectFailure(errno: EPERM), .connectionBlocked(EPERM))
        XCTAssertEqual(BrokerSocketError.connectFailure(errno: EACCES), .connectionBlocked(EACCES))
        for code in [ENOENT, ECONNREFUSED, ENOTDIR, ETIMEDOUT, EINVAL] {
            XCTAssertEqual(BrokerSocketError.connectFailure(errno: code), .notRunning, "errno \(code)")
        }
        XCTAssertEqual(BrokerSocketError.connectionBlocked(EPERM).errorDescription,
                       "The system blocked the connection to Ask Key, often because of a client sandbox; "
                           + "use Ask Key's MCP tools or run outside the sandbox.")
        XCTAssertEqual(BrokerSocketError.notRunning.errorDescription, "The Ask Key Broker is not running.")
    }

    func testUnreachableSocketPathIsBlockedForRequestsAndRuns() throws {
        let socketPath = try blockedSocketPath()
        let client = BrokerSocketClient(socketPath: socketPath)
        XCTAssertThrowsError(try client.send(.init(version: BrokerProtocolVersion.current, method: "health"))) {
            XCTAssertEqual($0 as? BrokerSocketError, .connectionBlocked(EACCES))
        }
        XCTAssertThrowsError(try client.run(.init(command: ["/usr/bin/true"], credentialNames: ["synthetic"]))) {
            XCTAssertEqual($0 as? BrokerSocketError, .connectionBlocked(EACCES))
        }
    }

    func testMissingOrRefusingSocketStillMeansNotRunning() throws {
        let directory = try shortDirectory()
        let missing = directory.appendingPathComponent("missing.sock").path
        XCTAssertThrowsError(try BrokerSocketClient(socketPath: missing).send(.init(version: 1, method: "health"))) {
            XCTAssertEqual($0 as? BrokerSocketError, .notRunning)
        }
        let refusing = directory.appendingPathComponent("refusing.sock").path
        try bindWithoutListening(at: refusing)
        XCTAssertThrowsError(try BrokerSocketClient(socketPath: refusing).send(.init(version: 1, method: "health"))) {
            XCTAssertEqual($0 as? BrokerSocketError, .notRunning)
        }
    }

    func testHelperCommandsSayTheConnectionWasBlocked() throws {
        let blocked = try blockedSocketPath()
        let expected = try Set([BrokerSocketError.connectionBlockedMessage, chineseBlockedMessage()].map { $0 + "\n" })
        for arguments in [["status"], ["health"], ["version"], ["run", "--credential", "synthetic", "--", "/usr/bin/true"]] {
            let result = try runHelper(arguments, socketPath: blocked)
            XCTAssertEqual(result.status, EXIT_FAILURE, arguments.joined(separator: " "))
            XCTAssertTrue(result.stdout.isEmpty, arguments.joined(separator: " "))
            XCTAssertTrue(expected.contains(result.stderr), "\(arguments): \(result.stderr)")
        }
        let missing = try shortDirectory().appendingPathComponent("missing.sock").path
        XCTAssertEqual(try runHelper(["status"], socketPath: missing).stderr, "The Ask Key Broker is not running.\n")
    }

    func testMCPKeepsBrokerUnavailableAndAddsTheBlockedReason() throws {
        let messages = try Set([BrokerSocketError.connectionBlockedMessage, chineseBlockedMessage()])
        let (process, input, output) = try startMCPHelper(socketPath: try blockedSocketPath())
        let connection = try connectionStatus(processInput: input, processOutput: output, id: 1)
        let failure = try callMCPTool(processInput: input, processOutput: output, id: 2, name: "list_credentials")
        XCTAssertEqual((failure["result"] as? [String: Any])?["isError"] as? Bool, true)
        let tool = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mcpText(failure).utf8)) as? [String: Any])
        for status in [connection, tool] {
            XCTAssertEqual(status["status"] as? String, "broker_unavailable", "Existing callers keep working")
            XCTAssertEqual(status["reason"] as? String, "connection_blocked")
            XCTAssertTrue(messages.contains(status["message"] as? String ?? ""), "\(status)")
            XCTAssertEqual(Set(status.keys), ["status", "reason", "message"])
        }
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let missing = try shortDirectory().appendingPathComponent("missing.sock").path
        let (unavailable, missingInput, missingOutput) = try startMCPHelper(socketPath: missing)
        let notRunning = try connectionStatus(processInput: missingInput, processOutput: missingOutput, id: 1)
        XCTAssertEqual(notRunning as NSDictionary, ["status": "broker_unavailable"] as NSDictionary,
                       "A Broker that is not running keeps today's status without a reason")
        try missingInput.fileHandleForWriting.close()
        unavailable.waitUntilExit()
    }

    // MARK: Helpers

    private func shortDirectory() throws -> URL {
        let directory = try physicalTestDirectory(URL(fileURLWithPath: "/tmp", isDirectory: true))
            .appendingPathComponent("ak-blk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock {
            chmod(directory.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    /// A socket path inside a directory this process may not search, so
    /// `connect` fails with EACCES, as a sandbox refusal does.
    private func blockedSocketPath() throws -> String {
        try XCTSkipIf(geteuid() == 0, "Directory permissions do not apply to root")
        let directory = try shortDirectory()
        XCTAssertEqual(chmod(directory.path, 0), 0)
        return directory.appendingPathComponent("broker.sock").path
    }

    private func bindWithoutListening(at path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BrokerSocketError.systemError("socket", errno) }
        defer { close(fd) }
        var address = try makeBrokerAddress(path: path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { throw BrokerSocketError.systemError("bind", errno) }
    }

    /// The Simplified Chinese text, read from the helper's shipped catalog.
    private func chineseBlockedMessage() throws -> String {
        let bundle = try XCTUnwrap(Bundle(url: Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("AskKey_AskKeyHelper.bundle")))
        let catalog = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "xcstrings"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
        let entry = (json["strings"] as? [String: Any])?[BrokerSocketError.connectionBlockedMessage] as? [String: Any]
        let unit = ((entry?["localizations"] as? [String: Any])?["zh-Hans"] as? [String: Any])?["stringUnit"]
        return try XCTUnwrap((unit as? [String: Any])?["value"] as? String)
    }

    private func runHelper(_ arguments: [String], socketPath: String) throws
        -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = try helperExecutable()
        process.arguments = arguments
        process.environment = helperTestEnvironment(overrides: ["ASKKEY_BROKER_SOCKET": socketPath])
        let output = Pipe(), error = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, String(decoding: stderr, as: UTF8.self))
    }
}
