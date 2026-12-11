import Foundation
import AskKeyBroker
import AskKeySystem

extension MCPHelperContract.Identity {
    static let copilotClient = MCPHelperContract.Identity(
        clientName: "copilot",
        clientVersion: "0",
        serverName: "askkey",
        serverVersion: AskKeyVersion.current
    )
}

extension CopilotMCPAdapter {
    /// How `copilot mcp get askkey --json` resolves the name.
    enum ClientView: Equatable { case absent, matching, different, disabled, overridden, unreadable }

    /// Readback, helper signature, the helper's MCP contract and Broker
    /// health, then Copilot's own resolution when the CLI is present. Without
    /// the CLI the check ends at the readback and the helper.
    func verify(_ surface: Surface) throws -> CopilotMCPConnectionStatus {
        func status(_ reason: String, helperVersion: String = "") -> CopilotMCPConnectionStatus {
            CopilotMCPConnectionStatus(
                connected: reason == "ok", reason: reason,
                installation: surface.installation, helperVersion: helperVersion
            )
        }
        guard try readFile().entry == .matching else { return status("configuration_mismatch") }
        if try isDisabledInSettings() { return status("entry_disabled") }
        guard signing.isTrusted(helperURL) else { return status("helper_signature") }
        let helper = try run(helperURL, ["mcp"], input: MCPHelperContract.requestPayload(.copilotClient))
        guard helper.status == 0,
              let inspected = try? MCPHelperContract.inspect(
                String(decoding: helper.stdout, as: UTF8.self), identity: .copilotClient
              ) else { return status("helper_contract") }
        let health = try run(helperURL, ["health"])
        guard health.status == 0,
              let decoded = try? JSONDecoder().decode(BrokerResponse.self, from: health.stdout),
              case .success(.health(let payload)) = decoded,
              payload.status == "ok", payload.version == BrokerProtocolVersion.current else {
            return status("broker_unhealthy", helperVersion: inspected.version)
        }
        if let cli = surface.cli {
            switch try clientView(cli) {
            case .matching: break
            case .disabled: return status("entry_disabled", helperVersion: inspected.version)
            case .overridden: return status("entry_overridden", helperVersion: inspected.version)
            // Copilot's exact "not found" answer although the user file holds Ask Key's entry.
            case .absent: return status("entry_not_loaded", helperVersion: inspected.version)
            case .different, .unreadable: return status("client_mismatch", helperVersion: inspected.version)
            }
        }
        return status("ok", helperVersion: inspected.version)
    }

    /// `get` reads the configuration without starting servers or signing in.
    /// It reports `source`, `enabled`, the server's members except a local
    /// `type`, and the tool filter; anything else is a different entry.
    func clientView(_ cli: URL) throws -> ClientView {
        let result = try run(cli, ["mcp", "get", "askkey", "--json"])
        guard result.status == 0 else {
            let notFound = String(decoding: result.stderr, as: UTF8.self)
                .split(whereSeparator: \.isNewline).contains { $0 == #"Error: Server "askkey" not found."# }
            let silent = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return result.status == 1 && notFound && silent ? .absent : .unreadable
        }
        guard let reported = try? JSONCDocument(result.stdout, syntax: .json).root.value,
              case .object(let servers) = reported, servers.count == 1,
              let entry = reported["askkey"], case .object(let members) = entry else { return .unreadable }
        guard case .string(let source)? = entry["source"] else { return .different }
        if !JSONCValue.sameScalars(source, "user") { return .overridden }
        if entry["enabled"] == .bool(false) { return .disabled }
        let reportedMembers: Set<String> = ["tools", "source", "command", "args", "enabled", "type"]
        guard members.allSatisfy({ reportedMembers.contains($0.key) }),
              entry["enabled"] == .bool(true),
              entry["type"] == nil || entry["type"] == .string("local") || entry["type"] == .string("stdio"),
              entry["command"] == .string(helperURL.path),
              entry["args"] == .array([.string("mcp")]),
              entry["tools"] == .array([.string("*")]) else { return .different }
        return .matching
    }

    /// A fixed environment: no inherited tokens and no `COPILOT_HOME`.
    /// Offline mode skips all network access (update checks and downloads
    /// included) but still runs the newest cached CLI package, the one the
    /// user's sessions run; `COPILOT_AUTO_UPDATE=false` would run the binary's
    /// bundled version instead. `PATH` includes the search directories so
    /// that an npm install finds `node`.
    func processEnvironment() -> [String: String] {
        [
            "HOME": homeDirectory.path,
            "PATH": (executableDirectories.map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
                .joined(separator: ":"),
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "NO_COLOR": "1",
            "TERM": "dumb",
            "COPILOT_OFFLINE": "true",
            "ASKKEY_BROKER_SOCKET": brokerSocketPath,
        ]
    }

    func run(_ executable: URL, _ arguments: [String], input: Data? = nil) throws -> RestrictedProcess.Result {
        if RestrictedProcessCancellation.current?() == true { throw CopilotMCPError.cancelled }
        do {
            let result = try RestrictedProcess.run(.init(
                executable: executable,
                arguments: arguments,
                environment: processEnvironment(),
                currentDirectory: homeDirectory,
                standardInput: input,
                timeout: commandTimeout,
                usesMonotonicClock: true,
                maximumOutputBytes: BrokerLimits.maximumResponseBytes,
                truncateOutput: false,
                terminationGrace: terminationGrace,
                isCancelled: RestrictedProcessCancellation.current
            ))
            guard !result.timedOut else { throw CopilotMCPError.timeout }
            return result
        } catch RestrictedProcess.Failure.cancelled {
            throw CopilotMCPError.cancelled
        } catch RestrictedProcess.Failure.outputTooLarge {
            throw CopilotMCPError.outputTooLarge
        } catch is RestrictedProcess.Failure {
            throw CopilotMCPError.processFailed
        }
    }
}
