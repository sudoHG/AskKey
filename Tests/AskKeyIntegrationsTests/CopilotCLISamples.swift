import Foundation

/// Output captured from Copilot CLI 1.0.122 in an isolated, signed-out home
/// (#397), with paths replaced by synthetic ones. None of it needs a sign-in.
enum CopilotCLISamples {
    /// `copilot --version` from the bundled binary.
    static let bundledVersion = "GitHub Copilot CLI 1.0.122.\nRun 'copilot update' to check for updates.\n"

    /// `copilot --version` from a package the CLI updated itself to, with
    /// `COPILOT_OFFLINE=true` (the JavaScript path drops the final period).
    static let updatedVersion = "GitHub Copilot CLI 1.0.130\n\nUpdate check skipped because offline mode is enabled.\n"

    /// The whole `~/.copilot/mcp-config.json` that
    /// `copilot mcp add askkey -- <helper> mcp` creates (mode 0600).
    static func addedConfig(helper: String) -> String {
        """
        {
          "mcpServers": {
            "askkey": {
              "tools": [
                "*"
              ],
              "type": "local",
              "command": "\(helper)",
              "args": [
                "mcp"
              ]
            }
          }
        }

        """
    }

    /// `copilot mcp get askkey --json` for that entry. A local server's
    /// `type` is not reported.
    static func getUser(helper: String, enabled: Bool = true) -> String {
        """
        {
          "askkey": {
            "tools": [
              "*"
            ],
            "source": "user",
            "command": "\(helper)",
            "args": [
              "mcp"
            ],
            "enabled": \(enabled)
          }
        }

        """
    }

    /// `get` when a trusted folder's `.mcp.json` defines `askkey`.
    static func getWorkspace(command: String, sourcePath: String) -> String {
        """
        {
          "askkey": {
            "tools": [
              "*"
            ],
            "sourcePath": "\(sourcePath)",
            "command": "\(command)",
            "args": [
              "mcp"
            ],
            "source": "workspace",
            "enabled": true
          }
        }

        """
    }

    /// `get` for an entry with an environment and a working directory.
    static func getWithEnvironment(helper: String) -> String {
        """
        {
          "askkey": {
            "tools": [
              "*"
            ],
            "source": "user",
            "command": "\(helper)",
            "args": [
              "mcp"
            ],
            "cwd": "/synthetic",
            "env": {
              "TOKEN": "synthetic"
            },
            "enabled": true
          }
        }

        """
    }

    /// `get` for a missing name: exit 1, stderr only.
    static let getNotFound = "Error: Server \"askkey\" not found.\n\nAvailable servers:\n  computer-use\n"

    /// `get` for a file Copilot rejects: exit 1, stderr only.
    static func getInvalid(path: String) -> String {
        "Error: Invalid MCP config at \(path): mcpServers: Required\n"
    }

    /// `copilot mcp list --json` after the add, with the bundled server's
    /// paths shortened. Ask Key does not call it.
    static func list(helper: String) -> String {
        """
        {
          "mcpServers": {
            "computer-use": {
              "tools": [
                "*"
              ],
              "command": "/synthetic/plugins/computer-use/computer-use-mcp",
              "args": [],
              "source": "builtin",
              "enabled": false
            },
            "askkey": {
              "tools": [
                "*"
              ],
              "source": "user",
              "command": "\(helper)",
              "args": [
                "mcp"
              ],
              "enabled": true
            }
          }
        }

        """
    }

    static let getHelp = """
        Usage: copilot mcp get [OPTIONS] <name>

        Show details for a specific MCP server.

        Options:
          -h, --help
                  Print help (see a summary with '-h')

              --json
                  Output as JSON

        """

    static let listHelp = """
        Usage: copilot mcp list [OPTIONS]

        List all configured MCP servers from all sources.

        Options:
          -h, --help
                  Print help (see a summary with '-h')

              --json
                  Output as JSON

        """
}
