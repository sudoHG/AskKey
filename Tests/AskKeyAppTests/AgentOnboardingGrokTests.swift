import Foundation
import XCTest
@testable import AskKeyAppKit

/// Grok CLI through the connector with an `askkey` entry already in the user
/// file (#423): what the file proves replaces an earlier result, and what
/// it cannot prove does not.
final class AgentOnboardingGrokTests: AskKeyAppTestCase {
    func testARemoteOrEditedEntryIsDefinitiveAndAnUnprovenOneIsNot() throws {
        let home = try GrokOnboardingHome()
        let helper = home.helper.path
        let cases: [(String, AgentOnboardingFailure)] = [
            // `remote_connector`
            ("[mcp_servers.askkey]\nurl = \"https://mcp.example.invalid/askkey\"\n", .nameConflict),
            // `command_mismatch`
            ("[mcp_servers.askkey]\ncommand = \"/usr/bin/true\"\nargs = [\"mcp\"]\nenabled = true\n", .nameConflict),
            // `not_configured`: Ask Key's command with arguments the reader does not match.
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\nargs = [\"serve\"]\nenabled = true\n", .verificationFailed),
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\n\"args\" = [\"mcp\"]\n", .verificationFailed),
            // `not_configured`: Ask Key's reader does not parse an inline entry.
            ("[mcp_servers]\naskkey = { command = \"\(helper)\", args = [\"mcp\"] }\n", .verificationFailed),
            // `list_unavailable`: Ask Key's own entry, also with literal strings, while Grok CLI does not answer.
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\nargs = [\"mcp\"]\nenabled = true\n", .verificationFailed),
            ("[mcp_servers.askkey]\ncommand = \"\(helper)\"\nargs = ['mcp']\nenabled = true\n", .verificationFailed),
        ]
        for (config, failure) in cases {
            try home.writeConfig(config)

            let report = try home.connector.check(.grok)

            XCTAssertEqual(report.failure, failure, config)
            XCTAssertEqual(report.replacesLastKnownResult, failure == .nameConflict, config)
            XCTAssertEqual(report.outcome, .existingConfigUnverified, config)
            XCTAssertEqual(report.discovery, .configured, config)
            XCTAssertNil(report.plan, config)
            XCTAssertEqual(try String(contentsOf: home.config, encoding: .utf8), config, config)
        }
    }
}

/// An isolated home for Grok CLI with the built Ask Key helper and Ask Key's
/// reviewed hook. Its `grok` answers nothing, so an installed Grok CLI never
/// runs and the check reads only the user file.
final class GrokOnboardingHome {
    let root: URL
    let home: URL
    let support: URL
    let helper: URL

    var config: URL { home.appendingPathComponent(".grok/config.toml") }

    var connector: AgentClientConnector {
        AgentClientConnector(home: home, supportDirectory: support, helperURL: helper)
    }

    init() throws {
        root = try physicalTestDirectory(URL(fileURLWithPath: "/tmp", isDirectory: true))
            .appendingPathComponent("ak-grok-\(UUID().uuidString.prefix(8))", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        helper = Bundle(for: AgentOnboardingGrokTests.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("askkey")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw NSError(domain: "AgentOnboardingGrokTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The Ask Key helper executable is not present in the test bundle."
            ])
        }
        let grok = home.appendingPathComponent(".local/bin/grok")
        for directory in [grok.deletingLastPathComponent(), config.deletingLastPathComponent(), support] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: NSNumber(value: 0o700)])
        }
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: home.path)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: grok)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: grok.path)
        let hook = try connector.commandDiscoveryContext(for: .grok).hook
        try hook.apply(plan: hook.preview())
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func writeConfig(_ text: String) throws {
        try Data(text.utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: config.path)
    }
}
