import AskKeyIntegrations
import AskKeySystem
import Foundation
import XCTest
@testable import AskKeyAppKit

final class AgentSettingsLookTests: XCTestCase {
    private struct Fixture {
        let client: AgentClient
        let home: URL
        let file: URL
        let directory: URL
        let executable: URL
        var helper: URL { home.appendingPathComponent("askkey") }
        var hook: URL? {
            if client == .codex { return home.appendingPathComponent(".codex/hooks.json") }
            return client.discoveryClient?.hooksURL(home: home)
        }
        var connector: AgentClientConnector {
            AgentClientConnector(home: home, supportDirectory: home.appendingPathComponent("support"), helperURL: helper)
        }

        init(_ client: AgentClient, home: URL) {
            self.client = client
            self.home = home
            let path: String
            let name: String
            switch client {
            case .claudeCode: (path, name) = (".claude.json", "claude")
            case .codex: (path, name) = (".codex/config.toml", "codex")
            case .cursor: (path, name) = (".cursor/mcp.json", "cursor")
            case .grok: (path, name) = (".grok/config.toml", "grok")
            case .copilot: (path, name) = (".copilot/mcp-config.json", "copilot")
            case .antigravity: (path, name) = (".gemini/config/mcp_config.json", "agy")
            case .opencode: (path, name) = (".config/opencode/opencode.jsonc", "opencode")
            }
            file = home.appendingPathComponent(path)
            directory = client == .claudeCode ? home.appendingPathComponent(".claude") : file.deletingLastPathComponent()
            executable = home.appendingPathComponent(".local/bin/" + name)
        }

        func configuration(command: String? = nil, argument: String = "mcp", disabled: Bool = false) throws -> Data {
            let path = command ?? helper.path
            if client == .codex || client == .grok {
                return Data("""
                [mcp_servers.askkey]
                command = "\(path)"
                args = ["\(argument)"]
                enabled = \(!disabled)
                """.utf8)
            }
            var member: [String: Any] = ["command": path, "args": [argument]]
            if client == .copilot {
                member["type"] = "local"
                member["tools"] = ["*"]
            }
            if client == .claudeCode { member["type"] = "stdio" }
            if client == .opencode { member = ["type": "local", "command": [path, argument]] }
            if disabled { member["disabled"] = true }
            let root: [String: Any] = client == .opencode
                ? ["mcp": ["servers": ["askkey": member]]] : ["mcpServers": ["askkey": member]]
            return try JSONSerialization.data(withJSONObject: root)
        }

        func installHook() throws {
            guard let hook else { return }
            let bytes: Data
            if let discovery = client.discoveryClient {
                bytes = try discovery.definition(helper: helper)
            } else {
                bytes = try XCTUnwrap(CodexDiscoveryHookConfiguration(
                    hooksURL: hook, backupDirectory: home
                ).preview().after)
            }
            try write(bytes, to: hook)
        }

        func write(_ bytes: Data, to url: URL, mode: Int = 0o600) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        func expect(_ expected: AgentAccessStatus, line: UInt = #line) {
            XCTAssertEqual(connector.look(client).status, expected, client.rawValue, line: line)
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("support").path))
        }
    }

    private func eachClient(_ body: (Fixture) throws -> Void) throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString)
        // Both RestrictedProcess launchers and Cursor's separate helper
        // launcher report here, as do config publication and keychain I/O.
        RuntimeOperationEvents.install { operation in XCTFail("Unexpected operation: \(operation)") }
        defer {
            RuntimeOperationEvents.install(nil)
            try? FileManager.default.removeItem(at: root)
        }
        for client in AgentClient.allCases {
            let home = root.appendingPathComponent(client.proofID)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try body(Fixture(client, home: home))
        }
    }

    func testInstallationWithoutSettingsDoesNotLaunchAnything() throws {
        try eachClient { fixture in
            fixture.expect(.notFound)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path), [])
            let spy = Data("#!/bin/sh\nexit 1\n".utf8)
            try fixture.write(spy, to: fixture.helper, mode: 0o700)
            try fixture.write(spy, to: fixture.executable, mode: 0o700)
            fixture.expect(.notConnected)
            try FileManager.default.removeItem(at: fixture.executable)
            fixture.expect(.notFound)
            try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
            fixture.expect(.notConnected)
        }
    }

    func testApplicationAlone() throws {
        try eachClient { fixture in
            let app: String
            switch fixture.client {
            case .codex: app = "Codex.app"
            case .cursor: app = "Cursor.app"
            // The Claude app is not Claude Code.
            case .claudeCode, .grok: return
            case .copilot: app = "Visual Studio Code - Insiders.app"
            case .antigravity: app = "Antigravity IDE.app"
            case .opencode: app = "OpenCode.app"
            }
            try FileManager.default.createDirectory(at: fixture.home.appendingPathComponent("Applications/" + app),
                                                    withIntermediateDirectories: true)
            fixture.expect(.notConnected)
        }
    }

    func testMatchingEntryNeedsItsExactReminderAndNeverRunsTheHelper() throws {
        try eachClient { fixture in
            try fixture.write(Data("#!/bin/sh\nexit 1\n".utf8), to: fixture.helper, mode: 0o700)
            let exact = try fixture.configuration()
            try fixture.write(exact, to: fixture.file)
            fixture.expect(fixture.client == .opencode ? .connected : .needsAttention)
            try fixture.installHook()
            fixture.expect(.connected)
            let before = fixture.connector.look(fixture.client)
            XCTAssertEqual(try Data(contentsOf: fixture.file), exact)
            for edit in [try fixture.configuration(command: "other"), try fixture.configuration(argument: "other"),
                         try fixture.configuration(disabled: true)] {
                try fixture.write(edit, to: fixture.file)
                fixture.expect(.needsAttention)
            }
            try fixture.write(exact, to: fixture.file)
            XCTAssertEqual(fixture.connector.look(fixture.client), before)
            if let hook = fixture.hook {
                let changed = String(decoding: try Data(contentsOf: hook), as: UTF8.self)
                    .replacingOccurrences(of: " hook ", with: " edited ")
                try fixture.write(Data(changed.utf8), to: hook)
                fixture.expect(.needsAttention)
            }
        }
    }

    func testDisabledOrOverriddenInAnotherSetting() throws {
        try eachClient { fixture in
            try fixture.write(fixture.configuration(), to: fixture.file)
            try fixture.installHook()
            switch fixture.client {
            case .copilot:
                try fixture.write(Data(#"{"disabledMcpServers":["askkey"]}"#.utf8),
                                  to: fixture.directory.appendingPathComponent("settings.json"))
            case .claudeCode:
                try fixture.write(Data(#"{"disableAllHooks":true}"#.utf8), to: XCTUnwrap(fixture.hook))
            case .opencode:
                try fixture.write(fixture.configuration(command: "other"),
                                  to: fixture.directory.appendingPathComponent("opencode.json"))
            case .codex:
                try fixture.write(fixture.configuration() + Data("\n[features]\nhooks = false\n".utf8), to: fixture.file)
            default: return
            }
            fixture.expect(.needsAttention)
        }
    }

    func testOnlyDisablingAnAskKeyHookAffectsCodex() throws {
        try eachClient { fixture in
            guard fixture.client == .codex else { return }
            try fixture.installHook()
            let path = try XCTUnwrap(fixture.hook).path
            for index in [1, 0] {
                let state = "\n[hooks.state.\"\(path):pre_tool_use:\(index):0\"]\nenabled = false\n"
                try fixture.write(fixture.configuration() + Data(state.utf8), to: fixture.file)
                fixture.expect(index == 0 ? .needsAttention : .connected)
            }
        }
    }

    func testClaudeCodeHistoryNeitherHidesNorChangesTheResult() throws {
        try eachClient { fixture in
            guard fixture.client == .claudeCode else { return }
            try fixture.installHook()
            var results: [AgentSettingsLook] = []
            for prompt in ["first", "second"] {
                var settings = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: fixture.configuration()) as? [String: Any]
                )
                let history = Array(repeating: prompt + String(repeating: "x", count: 1_000), count: 2_000)
                settings["projects"] = ["/synthetic": ["history": history]]
                let bytes = try JSONSerialization.data(withJSONObject: settings)
                XCTAssertGreaterThan(bytes.count, 1_048_576)
                try fixture.write(bytes, to: fixture.file)
                fixture.expect(.connected)
                results.append(fixture.connector.look(.claudeCode))
            }
            XCTAssertEqual(results[0], results[1])
            try fixture.write(fixture.configuration(argument: "other"), to: fixture.file)
            XCTAssertNotEqual(fixture.connector.look(.claudeCode).fingerprints, results[0].fingerprints)
        }
    }

    func testMalformedOversizedUnreadableAndLinkedFilesNeverOfferConnect() throws {
        try eachClient { fixture in
            for file in [fixture.file, fixture.hook].compactMap({ $0 }) {
                try fixture.write(Data("[broken".utf8), to: file)
                fixture.expect(.needsAttention)
                try fixture.write(Data(repeating: 32, count: 1_048_577), to: file)
                fixture.expect(.needsAttention)
                try fixture.write(Data("{}".utf8), to: file, mode: 0)
                fixture.expect(.needsAttention)
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: fixture.helper)
                fixture.expect(.needsAttention)
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    func testBackupSentenceDependsOnExistingSettingsRatherThanEntryPresence() throws {
        try eachClient { fixture in
            guard fixture.client == .copilot else { return }
            XCTAssertFalse(fixture.connector.look(.copilot).backsUpSettings)
            try fixture.write(Data(#"{"mcpServers":{}}"#.utf8), to: fixture.file)
            fixture.expect(.notConnected)
            XCTAssertTrue(fixture.connector.look(.copilot).backsUpSettings)
        }
    }
}
