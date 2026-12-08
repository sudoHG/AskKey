import Foundation
import XCTest
@testable import AskKeyIntegrations

/// `agy mcp list` output captured from agy 1.5.26 in a throwaway home with a
/// synthetic configuration.
final class AntigravityMCPListTests: XCTestCase {
    private typealias Row = AntigravityMCPList.Row

    static let captured = """
    NAME     TYPE   STATUS    COMMAND/URL
    askkey   stdio  enabled   /Applications/Ask Key.app/Contents/Helpers/askkey mcp
    off      stdio  disabled  /usr/bin/true
    other    stdio  enabled   /usr/bin/true a b c
    remote   http   enabled   https://example.invalid/mcp
    withcwd  stdio  enabled   /usr/bin/true

    """

    func testCapturedTableParsesByColumn() {
        XCTAssertEqual(AntigravityMCPList.rows(Self.captured), [
            Row(name: "askkey", type: "stdio", status: "enabled",
                commandLine: "/Applications/Ask Key.app/Contents/Helpers/askkey mcp"),
            Row(name: "off", type: "stdio", status: "disabled", commandLine: "/usr/bin/true"),
            Row(name: "other", type: "stdio", status: "enabled", commandLine: "/usr/bin/true a b c"),
            Row(name: "remote", type: "http", status: "enabled", commandLine: "https://example.invalid/mcp"),
            Row(name: "withcwd", type: "stdio", status: "enabled", commandLine: "/usr/bin/true"),
        ])
    }

    func testEmptyListHasNoRows() {
        XCTAssertEqual(AntigravityMCPList.rows("No MCP servers configured.\n"), [])
        XCTAssertEqual(AntigravityMCPList.rows("No MCP servers configured."), [])
    }

    func testColumnsAreCountedInCodePoints() {
        let output = "NAME       TYPE   STATUS   COMMAND/URL\nserveur-é  stdio  enabled  /usr/bin/true\n"
        XCTAssertEqual(AntigravityMCPList.rows(output), [
            Row(name: "serveur-é", type: "stdio", status: "enabled", commandLine: "/usr/bin/true"),
        ])
    }

    func testOtherOutputIsNotATable() {
        let outputs = [
            "",
            "[{\"name\": \"askkey\"}]\n",
            "Error: failed to parse mcp_config.json\n",
            "NAME TYPE STATUS\naskkey stdio enabled\n",
            "NAME    TYPE   STATUS   COMMAND/URL\naskkey stdio enabled /synthetic/askkey mcp\n",
            "NAME    TYPE   STATUS   COMMAND/URL\naskkey  stdio\n",
            "  NAME  TYPE   STATUS   COMMAND/URL\n",
            "No MCP servers configured.\nNAME  TYPE  STATUS  COMMAND/URL\n",
        ]
        for output in outputs {
            XCTAssertNil(AntigravityMCPList.rows(output), output)
        }
    }
}
