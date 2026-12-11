import Darwin
import CryptoKit
import Foundation
import AskKeySystem
import AskKeyBroker
import Security

extension CodexUserMCPAdapter {
    public func status() -> CodexConnectionStatus {
        do {
            try inspectConfigPath()
            try readBackAskKey()
            try verifyConnection()
            return .connected
        } catch {
            return .notConnected
        }
    }

    func readBackAskKey() throws {
        guard let current = try readConfig()?.text, hasExpectedAskKey(current) else {
            throw CodexUserMCPError.connectionFailed("config")
        }
    }

    private func hasExpectedAskKey(_ text: String) -> Bool {
        guard let entry = try? CodexAskKeyTOML.askKey(in: text) else { return false }
        return entry.enabled && entry.command == helperURL.path && entry.args == ["mcp"]
    }

    /// The `askkey` entry as the config file holds it. Runs nothing, so a
    /// failed connection check can tell a turned-off or edited entry apart
    /// from a helper or Broker problem.
    public func askKeyEntryState() -> CodexAskKeyEntryState {
        guard let text = try? readConfig()?.text else { return .unknown }
        return askKeyEntryState(in: text)
    }

    private func askKeyEntryState(in text: String) -> CodexAskKeyEntryState {
        guard let entry = try? CodexAskKeyTOML.askKey(in: text) else { return .unknown }
        if !entry.enabled { return .disabled }
        // The reader keeps an inline table's command quoted, so an inline
        // entry is never compared.
        if entry.inline { return .unknown }
        return entry.command == helperURL.path && entry.args == ["mcp"] ? .matching : .different
    }

    func assertTrustedHelper() throws {
        if !signing.isTrusted(helperURL) || isSymlink(helperURL)
            || !FileManager.default.isExecutableFile(atPath: helperURL.path) {
            throw CodexUserMCPError.connectionFailed("helper")
        }
    }

    func verifyConnection() throws {
        try assertTrustedHelper()
        do {
            let client = BrokerSocketClient(socketPath: brokerSocketPath)
            let health = try client.send(.init(version: BrokerProtocolVersion.current, method: "health"))
            guard case .success(.health(let payload)) = health, payload.status == "ok" else {
                throw CodexUserMCPError.connectionFailed("broker")
            }
            let version = try client.send(.init(version: BrokerProtocolVersion.current, method: "version"))
            guard case .success(.version(let payload)) = version,
                  payload.protocolVersion == BrokerProtocolVersion.current else {
                throw CodexUserMCPError.connectionFailed("version")
            }
        } catch let error as CodexUserMCPError {
            throw error
        } catch {
            throw CodexUserMCPError.connectionFailed("broker")
        }
        try verifyHelperMCP()
        if requiresCredentialDiscovery { try verifyCommandDiscoveryHelper() }
    }

    public func verifyCommandDiscoveryHelper() throws {
        try assertTrustedHelper()
        let response = try runProcess(executable: helperURL, arguments: ["hook", "capabilities"],
                                      environment: ProcessInfo.processInfo.environment)
        guard let data = response.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["protocolVersion"] as? Int == 1,
              let clients = json["clients"] as? [String], clients.contains("codex") else {
            throw CodexUserMCPError.connectionFailed("helper")
        }
    }

    private func verifyHelperMCP() throws {
        let identity = MCPHelperContract.Identity.askKeyHelper
        var environment = ProcessInfo.processInfo.environment
        environment["ASKKEY_BROKER_SOCKET"] = brokerSocketPath
        let response: String
        do {
            response = try runProcess(
                executable: helperURL,
                arguments: ["mcp"],
                environment: environment,
                standardInput: try MCPHelperContract.requestPayload(identity)
            )
        } catch {
            throw CodexUserMCPError.connectionFailed("protocol")
        }
        do {
            _ = try MCPHelperContract.inspect(response, identity: identity)
        } catch {
            throw CodexUserMCPError.connectionFailed("protocol")
        }
    }
}
