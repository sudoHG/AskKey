import AskKeyIntegrations
import Foundation

struct AgentSettingsLook: Equatable, Sendable {
    let status: AgentAccessStatus
    var fingerprints: [Data?] = []
    var backsUpSettings = false
    var complete = true

    func sameFiles(as other: Self) -> Bool {
        complete && other.complete && fingerprints == other.fingerprints
    }
}

extension AgentClientConnector {
    func look(_ client: AgentClient) -> AgentSettingsLook {
        guard let helper = try? resolvedHelperURL() else { return .init(status: .needsAttention, complete: false) }
        var reader = ClientSettingsReader(home: home, helper: helper)
        do {
            let matches: Bool
            switch client {
            case .codex: matches = try reader.codex()
            case .opencode: matches = try reader.openCode()
            case .claudeCode, .cursor, .grok, .copilot, .antigravity:
                guard let discovery = client.discoveryClient else { return .init(status: .needsAttention) }
                matches = try reader.commandClient(discovery)
            }
            let installed = reader.fingerprints.contains { $0 != nil } || isInstalled(client)
            return AgentSettingsLook(
                status: matches ? .connected : (installed ? .notConnected : .notFound),
                fingerprints: reader.fingerprints,
                backsUpSettings: reader.backsUpSettings
            )
        } catch {
            return AgentSettingsLook(status: .needsAttention, fingerprints: reader.fingerprints,
                                     backsUpSettings: reader.backsUpSettings, complete: reader.complete)
        }
    }

    func isInstalled(_ client: AgentClient) -> Bool {
        let folder: String
        let command: String
        let apps: [String]
        switch client {
        case .claudeCode: (folder, command, apps) = (".claude", "claude", [])
        case .codex: (folder, command, apps) = (".codex", "codex", ["Codex.app"])
        case .cursor: (folder, command, apps) = (".cursor", "cursor", ["Cursor.app"])
        case .grok: (folder, command, apps) = (".grok", "grok", [])
        case .copilot:
            (folder, command, apps) = (".copilot", "copilot", ["Visual Studio Code.app", "Visual Studio Code - Insiders.app"])
        case .antigravity:
            (folder, command, apps) = (".gemini/config", "agy", ["Antigravity.app", "Antigravity IDE.app"])
        case .opencode: (folder, command, apps) = (".config/opencode", "opencode", ["OpenCode.app"])
        }
        func directory(_ url: URL) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        if directory(home.appendingPathComponent(folder)) { return true }

        var bins = [installationHome.appendingPathComponent(".local/bin")]
        var applications = [installationHome.appendingPathComponent("Applications")]
        if client == .opencode { bins.append(installationHome.appendingPathComponent(".opencode/bin")) }
        if installationHome.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL {
            applications.append(URL(fileURLWithPath: "/Applications"))
            bins += [URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
            if client == .codex { bins.append(URL(fileURLWithPath: "/Applications/ChatGPT.app/Contents/Resources")) }
            if client == .claudeCode {
                let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
                bins += (path + ":/usr/bin:/bin").split(separator: ":").filter { $0.hasPrefix("/") }
                    .map { URL(fileURLWithPath: String($0)) }
            }
        }
        return applications.contains { root in apps.contains { directory(root.appendingPathComponent($0)) } }
            || bins.contains { bin in
                let url = bin.appendingPathComponent(command)
                return FileManager.default.isExecutableFile(atPath: url.path) && !directory(url)
            }
    }
}
