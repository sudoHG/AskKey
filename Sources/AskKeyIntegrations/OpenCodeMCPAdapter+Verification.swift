import Darwin
import Foundation
import AskKeyBroker
import AskKeySystem

extension MCPHelperContract.Identity {
    static let openCodeClient = MCPHelperContract.Identity(
        clientName: "opencode",
        clientVersion: "0",
        serverName: "askkey",
        serverVersion: AskKeyVersion.current
    )
}

/// Verification (ADR 0016): readback of the owned entry; OpenCode's own
/// resolution through `opencode debug config --pure`, which does not start
/// MCP servers; then the helper's signature, the MCPHelperContract probe and
/// Broker health.
///
/// OpenCode stamps `$schema` into every global file it loads that lacks one,
/// and a check must not change the user's files, nor a write touch a file Ask
/// Key would not restore. The resolution therefore runs only when every
/// global file already has a top-level `$schema`; otherwise verification is
/// the readback, the helper and the Broker, and an override in system or
/// managed settings is not seen.
extension OpenCodeMCPAdapter {
    /// Bounds what is read from `debug config`, the user's whole configuration.
    static let maximumResolvedConfigBytes = 4 * 1024 * 1024

    func status(_ detection: Detection) throws -> OpenCodeMCPStatus {
        func status(_ reason: String, helperVersion: String = "") -> OpenCodeMCPStatus {
            OpenCodeMCPStatus(connected: reason == "ok", reason: reason, version: detection.version,
                              helperVersion: helperVersion)
        }
        switch try entry.inspect(files.target().snapshot?.bytes).state {
        case .absent: return status("not_configured")
        case .different, .duplicate: return status("configuration_conflict")
        case .disabled: return status("configuration_disabled")
        case .matching: break
        }
        if files.loadLeavesFilesUnchanged() {
            switch try resolution(detection.executable) {
            case .matching: break
            case .missing: return status("client_mismatch")
            case .overridden: return status("client_override")
            case .unreadable: return status("client_unreadable")
            }
        }
        guard signing.isTrusted(helperURL) else { return status("helper_signature") }
        let helper = try run(helperURL, ["mcp"], environment: helperEnvironment, in: homeDirectory,
                             input: MCPHelperContract.requestPayload(.openCodeClient))
        guard helper.status == 0,
              let inspected = try? MCPHelperContract.inspect(
                String(decoding: helper.stdout, as: UTF8.self), identity: .openCodeClient
              ) else { return status("helper_contract") }
        let health = try run(helperURL, ["health"], environment: helperEnvironment, in: homeDirectory)
        guard health.status == 0,
              let decoded = try? JSONDecoder().decode(BrokerResponse.self, from: health.stdout),
              case .success(.health(let payload)) = decoded,
              payload.status == "ok", payload.version == BrokerProtocolVersion.current else {
            return status("broker_unhealthy", helperVersion: inspected.version)
        }
        return status("ok", helperVersion: inspected.version)
    }

    /// Runs `opencode debug config --pure` in a private empty directory, so
    /// no project configuration applies, with the fixed environment and the
    /// user's home. Its stdout holds provider keys: it is read up to a bound,
    /// parsed in memory and dropped; stderr, which can echo the file, is
    /// never read. Run only when every global file has `$schema`, which
    /// OpenCode would otherwise stamp into it.
    func resolution(_ executable: URL) throws -> OpenCodeResolution {
        let result: RestrictedProcess.Result
        do {
            result = try withPrivateDirectory { directory in
                try run(executable, ["debug", "config", "--pure"],
                        environment: openCodeEnvironment(executable, home: homeDirectory),
                        in: directory, maximumOutputBytes: Self.maximumResolvedConfigBytes)
            }
        } catch OpenCodeMCPError.outputTooLarge {
            return .unreadable
        }
        guard result.status == 0 else { return .unreadable }
        return OpenCodeResolution(output: result.stdout, expected: entry.value)
    }

    /// A fixed environment: no `OPENCODE_CONFIG*` or XDG overrides, tokens,
    /// shell startup variables or loader injection from the App's
    /// environment. `PATH` starts with the executable's own directory, so an
    /// `env node` launcher installed by npm or Homebrew still finds `node`.
    func openCodeEnvironment(_ executable: URL, home: URL) -> [String: String] {
        var directories: [String] = []
        for directory in [executable.deletingLastPathComponent().path,
                          "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        where !directories.contains(directory) {
            directories.append(directory)
        }
        return [
            "HOME": home.path,
            "PATH": directories.joined(separator: ":"),
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "NO_COLOR": "1",
        ]
    }

    private var helperEnvironment: [String: String] {
        [
            "HOME": homeDirectory.path,
            "PATH": "/usr/bin:/bin",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "NO_COLOR": "1",
            "ASKKEY_BROKER_SOCKET": brokerSocketPath,
        ]
    }

    /// A new `0700` directory under the App's temporary directory, removed
    /// with everything in it once `body` returns.
    func withPrivateDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("askkey-opencode-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw OpenCodeMCPError.processFailed }
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    /// Runs a process with stderr discarded and stdout bounded.
    func run(_ executable: URL, _ arguments: [String], environment: [String: String], in directory: URL,
             input: Data? = nil,
             maximumOutputBytes: Int = BrokerLimits.maximumResponseBytes) throws -> RestrictedProcess.Result {
        if RestrictedProcessCancellation.current?() == true { throw OpenCodeMCPError.cancelled }
        do {
            let result = try RestrictedProcess.run(.init(
                executable: executable,
                arguments: arguments,
                environment: environment,
                currentDirectory: directory,
                standardInput: input,
                timeout: commandTimeout,
                usesMonotonicClock: true,
                captureStderr: false,
                maximumOutputBytes: maximumOutputBytes,
                truncateOutput: false,
                terminationGrace: terminationGrace,
                isCancelled: RestrictedProcessCancellation.current
            ))
            guard !result.timedOut else { throw OpenCodeMCPError.timeout }
            return result
        } catch RestrictedProcess.Failure.cancelled {
            throw OpenCodeMCPError.cancelled
        } catch RestrictedProcess.Failure.outputTooLarge {
            throw OpenCodeMCPError.outputTooLarge
        } catch is RestrictedProcess.Failure {
            throw OpenCodeMCPError.processFailed
        }
    }
}
