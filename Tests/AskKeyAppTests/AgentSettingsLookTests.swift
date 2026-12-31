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

        func configuration(command: String? = nil, argument: String = "mcp", disabled: Bool = false,
                           trust: Bool = true, extra: String = "") throws -> Data {
            let path = command ?? helper.path
            if client == .codex || client == .grok {
                let server = """
                [mcp_servers.askkey]
                command = "\(path)"
                args = ["\(argument)"]
                enabled = \(!disabled)
                """
                return Data((server + "\n" + extra + (client == .codex && trust ? trustSettings : "")).utf8)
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

        var trustSettings: String {
            ["pre_tool_use", "post_tool_use"].map {
                "\n[hooks.state.\"\(hook!.path):\($0):0:0\"]\ntrusted_hash = \"sha256:synthetic\"\n"
            }.joined()
        }

        func installTestClient() throws {
            switch client {
            case .claudeCode:
                let script = """
                #!/bin/sh
                if [ "$1" = "--version" ]; then echo '2.1.1 (Claude Code)'; exit 0; fi
                if [ "$3" = "--help" ]; then echo "Usage: $2 --scope user"; exit 0; fi
                echo 'askkey:
                Scope: User config (available in all your projects)
                Type: stdio
                Command: \(helper.path)
                Args: mcp
                Status: ✔ Connected'
                """
                try write(Data(script.utf8), to: executable, mode: 0o700)
            case .opencode:
                try write(Data("#!/bin/sh\necho 1.19.6\n".utf8), to: executable, mode: 0o700)
            case .copilot, .antigravity:
                let name = client == .copilot ? "Visual Studio Code.app" : "Antigravity.app"
                let plist = ["CFBundleShortVersionString": client == .copilot ? "1.143.0" : "2.0.0"]
                let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try write(bytes, to: home.appendingPathComponent(name + "/Contents/Info.plist"))
            default: break
            }
        }

        // Exercise the entry decision used by the full check, before the
        // separate helper, Broker and discovery probes.
        func checkEntry() throws -> Bool {
            switch client {
            case .claudeCode:
                return try connector.claudeAdapter().plan().state == .matching
            case .codex:
                let adapter = try connector.codexAdapter(useNativeConfiguration: true)
                let accepted = adapter.askKeyEntryState() == .matching
                XCTAssertEqual((try? adapter.preview()) != nil, accepted)
                return accepted
            case .cursor:
                let adapter = CursorUserMCPAdapter(homeDirectory: home, backupDirectory: home, helperURL: helper,
                                                   brokerSocketPath: home.appendingPathComponent("missing.sock").path)
                let accepted = try adapter.status().configReady
                XCTAssertEqual((try? adapter.preview()) != nil, accepted)
                return accepted
            case .grok:
                let adapter = try connector.grokAdapter()
                // The synthetic home has no CLI. Only an accepted entry reaches the list probe.
                let accepted = try adapter.status().reason == "list_unavailable"
                XCTAssertEqual((try? adapter.preview()) != nil, accepted)
                return accepted
            case .copilot:
                return try CopilotMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                             brokerSocketPath: "", executableDirectories: [],
                                             applicationDirectories: [home]).plan().state == .matching
            case .antigravity:
                return try AntigravityMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                                 brokerSocketPath: "", agyCandidates: [],
                                                 applicationDirectories: [home]).plan().state == .matching
            case .opencode:
                return try OpenCodeMCPAdapter(homeDirectory: home, helperURL: helper, backupDirectory: home,
                                              brokerSocketPath: "", opencodeCandidates: [executable]).plan().state == .matching
            }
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

    private func eachClient(allowFixtureProcesses: Bool = false, _ body: (Fixture) throws -> Void) throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString)
        // Both RestrictedProcess launchers and Cursor's separate helper
        // launcher report here, as do config publication and keychain I/O.
        if !allowFixtureProcesses {
            RuntimeOperationEvents.install { operation in XCTFail("Unexpected operation: \(operation)") }
        }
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

    func testCodexRequiresTrustForBothHooks() throws {
        try eachClient { fixture in
            guard fixture.client == .codex else { return }
            try fixture.installHook()
            for trust in ["", fixture.trustSettings.replacingOccurrences(of: "post_tool_use", with: "other")] {
                try fixture.write(fixture.configuration(trust: false, extra: trust), to: fixture.file)
                fixture.expect(.needsAttention)
                XCTAssertTrue(fixture.connector.look(.codex).backsUpSettings)
            }
        }
    }

    func testMissingClientsCannotOfferAWrite() throws {
        try eachClient { fixture in
            guard fixture.client == .cursor || fixture.client == .grok else { return }
            func checkMissing() throws {
                do {
                    let report = try fixture.connector.check(fixture.client)
                    XCTAssertNil(report.plan)
                    XCTAssertEqual(report.failure, .cliMissing)
                } catch {
                    XCTAssertEqual(AgentOnboardingFailure.from(error), .cliMissing)
                }
            }
            try checkMissing()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.home.path), [])
            if fixture.client == .grok {
                try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
                try checkMissing()
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path), [])
            }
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
                let trusted = fixture.trustSettings.replacingOccurrences(
                    of: ":pre_tool_use:0:0\"]", with: ":pre_tool_use:0:0\"]" + (index == 0 ? "\nenabled = false" : "")
                )
                let extra = trusted + (index == 1 ? state : "")
                try fixture.write(fixture.configuration(trust: false, extra: extra), to: fixture.file)
                fixture.expect(index == 0 ? .needsAttention : .connected)
            }
        }
    }

    func testEntryDecisionsAgreeAcrossLookAndFullCheck() throws {
        try eachClient(allowFixtureProcesses: true) { fixture in
            try fixture.installTestClient()
            try fixture.installHook()
            var cases: [(String, Data, Bool)] = [
                ("original", try fixture.configuration(), true),
                ("disabled", try fixture.configuration(disabled: true), false),
                ("command", try fixture.configuration(command: "other"), false),
                ("argument", try fixture.configuration(argument: "other"), false)
            ]
            if fixture.client == .codex || fixture.client == .grok {
                for field in ["startup_timeout_sec = 5", "tool_timeout_sec = 9", "startup_timeout_ms = 500",
                              "required = true", "default_tools_approval_mode = \"prompt\"",
                              "tools.run.approval_mode = \"prompt\"",
                              "[mcp_servers.askkey.tools.run]\napproval_mode = \"prompt\""] {
                    cases.append((field, try fixture.configuration(extra: field), true))
                }
                for field in ["env = {}", "cwd = '/tmp'", "url = 'other'", "disabled = true",
                              "enabled_tools = ['run']", "tools.run.enabled = false",
                              "[mcp_servers.askkey.env]\nKEY = 'other'"] {
                    cases.append((field, try fixture.configuration(extra: field), false))
                }
            } else {
                let original = try JSONSerialization.jsonObject(with: fixture.configuration()) as! [String: Any]
                let openCode = fixture.client == .opencode
                let containers = original[openCode ? "mcp" : "mcpServers"] as! [String: Any]
                let servers = openCode ? containers["servers"] as! [String: Any] : containers
                var edits: [(String, Any, Bool)] = [
                    ("timeout", 5000, true), ("trust", true, true), ("disabled", false, true),
                    ("enabled", true, true), ("enabled", false, false), ("env", ["KEY": "value"], false),
                    ("cwd", "/tmp", false), ("url", "other", false), ("tools", ["run"], false),
                    ("disabledTools", ["run"], false)
                ]
                if fixture.client == .cursor { edits.append(("type", "stdio", true)) }
                for (key, value, accepted) in edits {
                    var entry = servers["askkey"] as! [String: Any]
                    entry[key] = value
                    let root: [String: Any] = openCode ? ["mcp": ["servers": ["askkey": entry]]]
                        : ["mcpServers": ["askkey": entry]]
                    cases.append((key, try JSONSerialization.data(withJSONObject: root), accepted))
                }
            }
            for (name, bytes, accepted) in cases {
                try fixture.write(bytes, to: fixture.file)
                let label = "\(fixture.client.rawValue) \(name)"
                let status = fixture.connector.look(fixture.client).status
                XCTAssertEqual(status, accepted ? .connected : .needsAttention, label)
                XCTAssertEqual(try fixture.checkEntry(), status == .connected, label)
                XCTAssertEqual(try Data(contentsOf: fixture.file), bytes, label)
            }
        }
    }

    func testAllFilesFingerprintEvenWhenOneIsConflicting() throws {
        try eachClient { fixture in
            try fixture.write(fixture.configuration(command: "other"), to: fixture.file)
            let first = fixture.connector.look(fixture.client)
            if fixture.client == .opencode {
                try fixture.write(Data("{}".utf8), to: fixture.directory.appendingPathComponent("config.json"))
            } else {
                try fixture.installHook()
            }
            let second = fixture.connector.look(fixture.client)
            XCTAssertFalse(first.sameFiles(as: second), fixture.client.rawValue)
            try FileManager.default.removeItem(at: fixture.file)
            try FileManager.default.createSymbolicLink(at: fixture.file, withDestinationURL: fixture.helper)
            let unreadable = fixture.connector.look(fixture.client)
            XCTAssertFalse(unreadable.sameFiles(as: fixture.connector.look(fixture.client)))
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
                settings["cut"] = "CUT"
                // Claude Code cuts prompts, sometimes in the middle of an emoji.
                let text = String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
                    .replacingOccurrences(of: "\"CUT\"", with: #""\ud83d""#)
                let bytes = Data(text.utf8)
                XCTAssertThrowsError(try JSONSerialization.jsonObject(with: bytes))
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
