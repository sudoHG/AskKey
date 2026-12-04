import XCTest
@testable import AskKeyBroker

/// The helper refuses a first word `env` would have consumed with a clear
/// message and never contacts the Broker; the Broker refuses it as well.
final class HelperRunProgramNameTests: HelperMCPTestCase {
    private let invalidCommands = [["NODE_ENV=production"], ["-i", "/usr/bin/true"], ["", "/usr/bin/true"]]

    func testCLIRefusesFirstWordsEnvWouldConsumeBeforeContactingTheBroker() throws {
        let (socketPath, captured) = try startRecordingBroker()
        for command in invalidCommands {
            let process = Process()
            process.executableURL = try helperExecutable()
            process.arguments = ["run", "--credential", "Synthetic", "--"] + command
            process.environment = helperTestEnvironment(overrides: ["ASKKEY_BROKER_SOCKET": socketPath])
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            let error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            addTeardownBlock { if process.isRunning { process.terminate() } }
            process.waitUntilExit()
            XCTAssertNotEqual(process.terminationStatus, 0, "\(command)")
            XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty, "\(command)")
            let message = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertTrue(message.contains("Start the command with the program to run"), message)
            XCTAssertNil(captured.request, "\(command) must not reach the Broker")
        }
    }

    func testMCPRefusesFirstWordsEnvWouldConsumeBeforeContactingTheBroker() throws {
        let (socketPath, captured) = try startRecordingBroker()
        let (process, input, output) = try startMCPHelper(socketPath: socketPath)
        for command in invalidCommands {
            let response = try exchangeMCP(input: input, output: output, object: [
                "jsonrpc": "2.0", "id": UUID().uuidString, "method": "tools/call", "params": [
                    "name": "run", "arguments": ["credentials": ["Synthetic"], "command": command,
                                                 "operation_id": UUID().uuidString, "cwd": "/"],
                ],
            ])
            XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, true, "\(command)")
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mcpText(response).utf8)) as? [String: String])
            XCTAssertEqual(payload["status"], "invalid_command", "\(command)")
            XCTAssertTrue(payload["next_step"]?.contains("Start the command with the program to run") == true, "\(command)")
            XCTAssertNil(captured.request, "\(command) must not reach the Broker")
        }
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func startRecordingBroker() throws -> (String, RuntimeRequestRecorder) {
        let directory = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("ak-name-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let socketPath = directory.appendingPathComponent("broker.sock").path
        let captured = RuntimeRequestRecorder()
        let server = BrokerSocketServer(socketPath: socketPath, handler: .init(
            catalog: { _ in [] }, requestStatus: { _, _ in nil },
            textRun: { request, _, _ in captured.record(request); return .exited(0) }
        ))
        try server.start()
        addTeardownBlock { server.stop() }
        return (socketPath, captured)
    }
}
