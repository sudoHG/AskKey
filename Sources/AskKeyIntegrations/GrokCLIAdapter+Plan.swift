import Darwin
import Foundation
import AskKeySystem
import AskKeyBroker
import CryptoKit

extension GrokCLIAdapter {
    /// Does not invoke Grok, create a diagnostics home, or write configuration.
    public func hasConfiguration() throws -> Bool {
        try inspectConfigFile()
        let text = try readOriginal().text ?? ""
        _ = try GrokUserTOML.parse(text)
        do {
            return try CodexAskKeyTOML.hasServer(in: text, named: serverName)
        } catch {
            throw GrokCLIAdapterError.invalidConfig
        }
    }

    static func acceptedEntry(in text: String, helper: String) throws -> Bool {
        _ = try GrokUserTOML.parse(text)
        guard try CodexAskKeyTOML.hasServer(in: text, named: "askkey") else { return false }
        guard try CodexAskKeyTOML.entryState(in: text, helper: helper, grok: true) == .matching else {
            throw GrokCLIAdapterError.invalidConfig
        }
        return true
    }

    package func usableCLI() throws -> Bool {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: grokExecutable.path, isDirectory: &directory),
              !directory.boolValue, FileManager.default.isExecutableFile(atPath: grokExecutable.path) else { return false }
        try prepareIsolatedHome()
        return canUseOfficialGrok()
    }

    public func preview() throws -> String {
        try prepareIsolatedHome()
        try inspectConfigFile()
        let original = try readOriginal().text ?? ""
        try validateUserTOML(original)
        if try Self.acceptedEntry(in: original, helper: helperExecutable.path) {
            return GrokUserTOML.redactedDiff(before: original, after: original)
        }
        let desired = try GrokUserTOML.upsertStdio(
            in: original,
            serverName: serverName,
            command: helperExecutable.path,
            args: ["mcp"],
            env: [:]
        )
        return GrokUserTOML.redactedDiff(before: original, after: desired)
    }

}
