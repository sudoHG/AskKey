import Darwin
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyIntegrations

final class CopilotMCPAdapterTests: XCTestCase {
    private let cliOnly = CopilotInstallation(cliVersion: "1.0.122", vscodeVersion: nil)

    func testAbsentFileIsCreatedExactlyAsCopilotWritesItAndVerified() throws {
        let fixture = try CopilotMCPFixture()
        let adapter = fixture.adapter()
        XCTAssertEqual(try adapter.plan(), CopilotMCPPlan(installation: cliOnly, state: .absent))
        let status = try adapter.connect()
        XCTAssertEqual(status, CopilotMCPConnectionStatus(
            connected: true, reason: "ok", installation: cliOnly, helperVersion: AskKeyVersion.current
        ))
        XCTAssertEqual(try fixture.config(), CopilotCLISamples.addedConfig(helper: fixture.helper.path))
        XCTAssertEqual(try fixture.mode(of: fixture.configURL), 0o600)
        XCTAssertEqual(try fixture.mode(of: fixture.copilotDirectory), 0o700)
        XCTAssertEqual(fixture.leftovers(), [])
        XCTAssertEqual(fixture.helperCalls, ["mcp", "health"])
        let initialize = try XCTUnwrap(fixture.controlValue("requests")?.split(whereSeparator: \.isNewline).first)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(initialize.utf8)) as? [String: Any])
        let clientInfo = (request["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
        XCTAssertEqual(clientInfo?["name"] as? String, "copilot")
        let preflight = ["--version", "mcp get --help", "mcp list --help"]
        XCTAssertEqual(fixture.calls, preflight + ["mcp get askkey --json"] + preflight
            + ["mcp get askkey --json", "mcp get askkey --json"])
        XCTAssertFalse(fixture.calls.contains("mcp list --json"), "list is never needed")
    }

    func testEntryIsAddedNextToOtherServersAndCommentsWithTheFilesMode() throws {
        let fixture = try CopilotMCPFixture()
        let original = """
            {
              // Servers added by hand.
              "mcpServers": {
                "other": {"type": "local", "command": "/synthetic/other", "args": [], "env": {"TOKEN": "synthetic"}},
              },
            }

            """
        try fixture.writeConfig(original, mode: 0o644)
        XCTAssertTrue(try fixture.adapter().connect().connected)
        let written = try fixture.config()
        XCTAssertTrue(written.hasPrefix("""
            {
              // Servers added by hand.
              "mcpServers": {
                "other": {"type": "local", "command": "/synthetic/other", "args": [], "env": {"TOKEN": "synthetic"}},
                "askkey": {
            """))
        XCTAssertEqual(try fixture.mode(of: fixture.configURL), 0o644)
        XCTAssertEqual(fixture.leftovers(), [], "The backup is discarded after a verified connection")
        XCTAssertTrue(try fixture.adapter().uninstall())
        XCTAssertEqual(try fixture.config(), original)
    }

    func testMatchingEntryIsVerifiedWithoutWriting() throws {
        let fixture = try CopilotMCPFixture()
        let captured = CopilotCLISamples.addedConfig(helper: fixture.helper.path)
        try fixture.writeConfig(captured)
        let inode = try fixture.inode(of: fixture.configURL)
        XCTAssertEqual(try fixture.adapter().plan().state, .matching)
        XCTAssertTrue(try fixture.adapter().connect().connected)
        XCTAssertEqual(try fixture.inode(of: fixture.configURL), inode)
        XCTAssertEqual(try fixture.config(), captured)
        XCTAssertEqual(fixture.leftovers(), [])
    }

    func testCopilotReportingAnotherSourceOrADisabledEntryIsAConflict() throws {
        for (mode, state, error) in [
            ("workspace", CopilotMCPPlan.State.overridden, CopilotMCPError.overriddenEntry),
            ("disabled", .disabled, .disabledEntry),
        ] {
            for withEntry in [false, true] {
                let fixture = try CopilotMCPFixture()
                if withEntry { try fixture.writeConfig(CopilotCLISamples.addedConfig(helper: fixture.helper.path)) }
                let before = try? fixture.config()
                try fixture.set("get-mode", mode)
                XCTAssertEqual(try fixture.adapter().plan().state, state, mode)
                XCTAssertThrowsError(try fixture.adapter().connect()) { XCTAssertEqual($0 as? CopilotMCPError, error) }
                XCTAssertEqual(try? fixture.config(), before)
                XCTAssertEqual(fixture.helperCalls, [])
            }
        }
    }

    func testCopilotSeeingAnEntryTheFileLacksIsAConflict() throws {
        let fixture = try CopilotMCPFixture()
        try fixture.set("get-mode", "environment")
        XCTAssertEqual(try fixture.adapter().plan().state, .different)
        XCTAssertThrowsError(try fixture.adapter().connect()) { XCTAssertEqual($0 as? CopilotMCPError, .conflictingEntry) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
    }

    func testUnreadableAnswersFromCopilotStopBeforeWriting() throws {
        for mode in ["invalid", "garbage", "other-failure"] {
            let fixture = try CopilotMCPFixture()
            try fixture.set("get-mode", mode)
            XCTAssertThrowsError(try fixture.adapter().plan(), mode) {
                XCTAssertEqual($0 as? CopilotMCPError, .invalidConfiguration)
            }
            XCTAssertThrowsError(try fixture.adapter().connect(), mode)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path), mode)
        }
    }

    func testFailedVerificationRemovesTheEntryAgain() throws {
        let cases: [(String, String, String)] = [
            ("helper-mode", "nonzero", "helper_contract"),
            ("helper-mode", "malformed", "helper_contract"),
            ("helper-mode", "unhealthy", "broker_unhealthy"),
            ("get-mode", "missing-when-ours", "client_mismatch"),
        ]
        for (control, value, reason) in cases {
            for original in [nil, "{\n  \"mcpServers\": {}\n}\n"] {
                let fixture = try CopilotMCPFixture()
                if let original { try fixture.writeConfig(original, mode: 0o640) }
                try fixture.set(control, value)
                XCTAssertThrowsError(try fixture.adapter().connect(), value) {
                    XCTAssertEqual($0 as? CopilotMCPError, .verificationFailed(reason))
                }
                XCTAssertEqual(try? fixture.config(), original, value)
                if original != nil { XCTAssertEqual(try fixture.mode(of: fixture.configURL), 0o640) }
                XCTAssertEqual(fixture.leftovers(), [], value)
            }
        }
    }

    func testUntrustedHelperIsRemovedAgainWithoutRunningIt() throws {
        let fixture = try CopilotMCPFixture()
        XCTAssertThrowsError(try fixture.adapter(signing: CodexHelperSigning { _ in false }).connect()) {
            XCTAssertEqual($0 as? CopilotMCPError, .verificationFailed("helper_signature"))
        }
        XCTAssertEqual(fixture.helperCalls, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
    }

    func testTimeoutDuringVerificationRemovesTheEntryAgain() throws {
        let fixture = try CopilotMCPFixture()
        try fixture.set("get-mode", "sleep-when-ours")
        XCTAssertThrowsError(try fixture.adapter(timeout: 1).connect()) {
            XCTAssertEqual($0 as? CopilotMCPError, .verificationFailed("timeout"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configURL.path))
    }

    func testAnEditDuringVerificationIsLeftAloneAndTheBackupKept() throws {
        let fixture = try CopilotMCPFixture()
        let original = "{\n  \"mcpServers\": {}\n}\n"
        try fixture.writeConfig(original)
        try fixture.set("helper-mode", "edit-config")
        var backup: URL?
        XCTAssertThrowsError(try fixture.adapter().connect()) {
            guard case .restoreFailed(let kept)? = $0 as? CopilotMCPError else { return XCTFail("\($0)") }
            backup = kept
        }
        XCTAssertEqual(try fixture.config(), "{\"mcpServers\": {\"edited\": {}}}\n")
        let kept = try XCTUnwrap(backup)
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), original)
        XCTAssertEqual(kept.deletingLastPathComponent().standardizedFileURL, fixture.backups.standardizedFileURL)
    }

    func testAnEditBetweenPlanAndWriteWritesNothing() throws {
        let fixture = try CopilotMCPFixture()
        try fixture.writeConfig("{\n  \"mcpServers\": {}\n}\n")
        let edited = "{\n  \"mcpServers\": {},\n  \"theme\": \"synthetic\"\n}\n"
        try fixture.set("get-edit", edited)
        XCTAssertThrowsError(try fixture.adapter().connect()) {
            XCTAssertEqual($0 as? CopilotMCPError, .configurationChanged)
        }
        XCTAssertEqual(try fixture.config(), edited)
        XCTAssertEqual(fixture.leftovers(), [])
        XCTAssertEqual(fixture.helperCalls, [])
    }

    func testVerifyReportsEachMismatchWithoutWriting() throws {
        let fixture = try CopilotMCPFixture()
        XCTAssertEqual(try fixture.adapter().verify().reason, "configuration_mismatch")
        try fixture.writeConfig(CopilotCLISamples.addedConfig(helper: fixture.helper.path))
        let captured = try fixture.config()
        for (control, value, reason) in [
            ("get-mode", "workspace", "entry_overridden"),
            ("get-mode", "disabled", "entry_disabled"),
            ("get-mode", "environment", "client_mismatch"),
            ("get-mode", "garbage", "client_mismatch"),
            ("get-mode", "missing-when-ours", "client_mismatch"),
            ("helper-mode", "unhealthy", "broker_unhealthy"),
        ] {
            try fixture.set("get-mode", "auto")
            try fixture.set("helper-mode", "ok")
            try fixture.set(control, value)
            let status = try fixture.adapter().verify()
            XCTAssertFalse(status.connected, value)
            XCTAssertEqual(status.reason, reason, value)
            if !["workspace", "disabled"].contains(value) {
                XCTAssertEqual(try fixture.adapter().connect().reason, reason, "connect only verifies a matching entry")
            }
            XCTAssertEqual(try fixture.config(), captured)
        }
        try fixture.writeSettings(#"{"disabledMcpServers": ["askkey"]}"#)
        XCTAssertEqual(try fixture.adapter().verify().reason, "entry_disabled")
    }

    func testVSCodeOnlyVerificationEndsAtTheHelperChecks() throws {
        let fixture = try CopilotMCPFixture(cli: false)
        try fixture.installVSCode(version: "1.146.0")
        let installation = CopilotInstallation(cliVersion: nil, vscodeVersion: "1.146.0")
        XCTAssertEqual(try fixture.adapter().plan(), CopilotMCPPlan(installation: installation, state: .absent))
        let status = try fixture.adapter().connect()
        XCTAssertEqual(status, CopilotMCPConnectionStatus(
            connected: true, reason: "ok", installation: installation, helperVersion: AskKeyVersion.current
        ))
        XCTAssertEqual(try fixture.config(), CopilotCLISamples.addedConfig(helper: fixture.helper.path))
        XCTAssertEqual(fixture.calls, [])
        XCTAssertEqual(fixture.helperCalls, ["mcp", "health"])
    }

    func testUninstallRemovesOnlyAskKeysEnabledEntry() throws {
        let fixture = try CopilotMCPFixture(cli: false)
        XCTAssertFalse(try fixture.adapter().uninstall(), "No file, nothing to remove")
        try fixture.writeConfig(CopilotCLISamples.addedConfig(helper: fixture.helper.path))
        try fixture.writeSettings(#"{"disabledMcpServers": ["askkey"]}"#)
        XCTAssertThrowsError(try fixture.adapter().uninstall()) {
            XCTAssertEqual($0 as? CopilotMCPError, .disabledEntry)
        }
        try fixture.writeSettings(#"{"disabledMcpServers": ["other"]}"#)
        XCTAssertTrue(try fixture.adapter().uninstall())
        XCTAssertEqual(try fixture.config(), "{\n  \"mcpServers\": {\n  }\n}\n")
        XCTAssertEqual(fixture.leftovers(), [])
        XCTAssertFalse(try fixture.adapter().uninstall())
        XCTAssertEqual(fixture.calls, [], "Uninstall needs neither the CLI nor VS Code")
    }
}
