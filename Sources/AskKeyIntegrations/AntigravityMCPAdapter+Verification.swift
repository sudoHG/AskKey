import Foundation
import AskKeyBroker
import AskKeySystem

extension MCPHelperContract.Identity {
    static let antigravityClient = MCPHelperContract.Identity(
        clientName: "antigravity",
        clientVersion: "0",
        serverName: "askkey",
        serverVersion: AskKeyVersion.current
    )
}

/// Verification (ADR 0016): readback of the owned entry; with `agy`, its
/// own listing must show `askkey` as an enabled stdio server with the
/// expected command line, which proves agy resolves this file but not that
/// the server starts; then the helper's signature, the MCPHelperContract
/// probe and Broker health. Without `agy` there is no client check.
extension AntigravityMCPAdapter {
    func status(_ detection: Detection) throws -> AntigravityMCPStatus {
        func status(_ reason: String, helperVersion: String = "") -> AntigravityMCPStatus {
            AntigravityMCPStatus(connected: reason == "ok", reason: reason,
                                 installation: detection.installation, helperVersion: helperVersion)
        }
        if let problem = try configurationProblem(agy: detection.agy) { return status(problem) }
        let helper = try helperCheck()
        return status(helper.problem ?? "ok", helperVersion: helper.version)
    }

    /// Readback of the owned entry and, with `agy`, its listing; nil when both pass.
    func configurationProblem(agy: URL?) throws -> String? {
        switch try entry.state(of: read()?.bytes) {
        case .absent: return "not_configured"
        case .different: return "configuration_conflict"
        case .disabled: return "configuration_disabled"
        case .matching: break
        }
        if let agy, try !agyListsEntry(agy) { return "client_mismatch" }
        return nil
    }

    /// The helper's signature, the MCPHelperContract probe and Broker health,
    /// which do not depend on the file.
    func helperCheck() throws -> (problem: String?, version: String) {
        guard signing.isTrusted(helperURL) else { return ("helper_signature", "") }
        let helper = try run(helperURL, ["mcp"], input: MCPHelperContract.requestPayload(.antigravityClient))
        guard helper.status == 0,
              let inspected = try? MCPHelperContract.inspect(
                String(decoding: helper.stdout, as: UTF8.self), identity: .antigravityClient
              ) else { return ("helper_contract", "") }
        let health = try run(helperURL, ["health"])
        guard health.status == 0,
              let decoded = try? JSONDecoder().decode(BrokerResponse.self, from: health.stdout),
              case .success(.health(let payload)) = decoded,
              payload.status == "ok", payload.version == BrokerProtocolVersion.current else {
            return ("broker_unhealthy", inspected.version)
        }
        return (nil, inspected.version)
    }

    private func agyListsEntry(_ agy: URL) throws -> Bool {
        let listed = try run(agy, ["mcp", "list"])
        guard listed.status == 0,
              let rows = AntigravityMCPList.rows(String(decoding: listed.stdout, as: UTF8.self)) else { return false }
        let askkey = rows.filter { $0.name == "askkey" }
        return askkey == [.init(name: "askkey", type: "stdio", status: "enabled", commandLine: helperURL.path + " mcp")]
    }

    /// A fixed environment: no tokens, Antigravity or Gemini overrides, shell
    /// startup variables or loader injection from the App's environment.
    private var environment: [String: String] {
        [
            "HOME": homeDirectory.path,
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "NO_COLOR": "1",
            "ASKKEY_BROKER_SOCKET": brokerSocketPath,
        ]
    }

    func run(_ executable: URL, _ arguments: [String], input: Data? = nil) throws -> RestrictedProcess.Result {
        if RestrictedProcessCancellation.current?() == true { throw AntigravityMCPError.cancelled }
        do {
            let result = try RestrictedProcess.run(.init(
                executable: executable,
                arguments: arguments,
                environment: environment,
                currentDirectory: homeDirectory,
                standardInput: input,
                timeout: commandTimeout,
                usesMonotonicClock: true,
                maximumOutputBytes: BrokerLimits.maximumResponseBytes,
                truncateOutput: false,
                terminationGrace: terminationGrace,
                isCancelled: RestrictedProcessCancellation.current
            ))
            guard !result.timedOut else { throw AntigravityMCPError.timeout }
            return result
        } catch RestrictedProcess.Failure.cancelled {
            throw AntigravityMCPError.cancelled
        } catch RestrictedProcess.Failure.outputTooLarge {
            throw AntigravityMCPError.outputTooLarge
        } catch is RestrictedProcess.Failure {
            throw AntigravityMCPError.processFailed
        }
    }
}
