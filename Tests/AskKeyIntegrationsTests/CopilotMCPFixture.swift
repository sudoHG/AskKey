import Darwin
import Foundation
import AskKeyBroker
@testable import AskKeyIntegrations
@testable import AskKeyUnitTestSupport

/// An isolated home with a fake `copilot` and a fake helper. The fakes only
/// read and write files under this fixture; neither runs Copilot or Ask Key.
final class CopilotMCPFixture {
    let root: URL
    let home: URL
    let bin: URL
    let applications: URL
    let control: URL
    let backups: URL
    let cli: URL
    let helper: URL

    var copilotDirectory: URL { home.appendingPathComponent(".copilot", isDirectory: true) }
    var configURL: URL { copilotDirectory.appendingPathComponent("mcp-config.json") }
    var settingsURL: URL { copilotDirectory.appendingPathComponent("settings.json") }

    init(cli installed: Bool = true) throws {
        root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("askkey-copilot-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        bin = root.appendingPathComponent("bin", isDirectory: true)
        applications = root.appendingPathComponent("Applications", isDirectory: true)
        control = root.appendingPathComponent("control", isDirectory: true)
        backups = root.appendingPathComponent("support/client-backups/copilot", isDirectory: true)
        cli = bin.appendingPathComponent("copilot")
        helper = home.appendingPathComponent("Ask Key.app/Contents/Helpers/askkey")
        for url in [home, bin, applications, control, helper.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try set("version", CopilotCLISamples.bundledVersion)
        try set("help-mode", "ok")
        try set("get-mode", "auto")
        try set("helper-mode", "ok")
        let outputs = [
            "get-help": CopilotCLISamples.getHelp,
            "list-help": CopilotCLISamples.listHelp,
            "list": CopilotCLISamples.list(helper: helper.path),
            "get-user": CopilotCLISamples.getUser(helper: helper.path),
            "get-disabled": CopilotCLISamples.getUser(helper: helper.path, enabled: false),
            "get-workspace": CopilotCLISamples.getWorkspace(
                command: "/synthetic/other", sourcePath: "/synthetic/project/.mcp.json"
            ),
            "get-environment": CopilotCLISamples.getWithEnvironment(helper: helper.path),
            "get-invalid": CopilotCLISamples.getInvalid(path: configURL.path),
            "get-not-found": CopilotCLISamples.getNotFound,
        ]
        for (name, output) in outputs { try set(name, output) }
        if installed { try install(cli, script: cliScript) }
        try install(helper, script: helperScript)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func adapter(signing: CodexHelperSigning = .development, timeout: TimeInterval = 12) -> CopilotMCPAdapter {
        var adapter = CopilotMCPAdapter(
            homeDirectory: home, helperURL: helper, backupDirectory: backups,
            brokerSocketPath: root.appendingPathComponent("synthetic.sock").path,
            signing: signing, executableDirectories: [bin], applicationDirectories: [applications]
        )
        adapter.commandTimeout = timeout
        return adapter
    }

    // MARK: Control files for the fakes

    func set(_ name: String, _ value: String) throws {
        try Data(value.utf8).write(to: control.appendingPathComponent(name))
    }

    func controlValue(_ name: String) -> String? {
        try? String(contentsOf: control.appendingPathComponent(name), encoding: .utf8)
    }

    var calls: [String] {
        (controlValue("calls") ?? "").split(whereSeparator: \.isNewline).map(String.init)
    }

    var helperCalls: [String] {
        (controlValue("helper-calls") ?? "").split(whereSeparator: \.isNewline).map(String.init)
    }

    // MARK: Client files

    func writeConfig(_ text: String, mode: mode_t = 0o600) throws {
        try FileManager.default.createDirectory(at: copilotDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: configURL)
        check(chmod(configURL.path, mode))
    }

    func writeSettings(_ text: String) throws {
        try FileManager.default.createDirectory(at: copilotDirectory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: settingsURL)
        check(chmod(settingsURL.path, 0o600))
    }

    func config() throws -> String {
        try String(contentsOf: configURL, encoding: .utf8)
    }

    func mode(of url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return info.st_mode & 0o777
    }

    func inode(of url: URL) throws -> ino_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return info.st_ino
    }

    /// Backups and temporaries Ask Key left behind.
    func leftovers() -> [String] {
        let backups = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        let temporaries = ((try? FileManager.default.contentsOfDirectory(atPath: copilotDirectory.path)) ?? [])
            .filter { $0.hasPrefix(".askkey-") }
        return (backups + temporaries).sorted()
    }

    func installVSCode(version: String, insiders: Bool = false, in directory: URL? = nil) throws {
        let name = insiders ? "Visual Studio Code - Insiders.app" : "Visual Studio Code.app"
        let contents = (directory ?? applications).appendingPathComponent("\(name)/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": version, "CFBundleIdentifier": "com.microsoft.VSCode"],
            format: .xml, options: 0
        )
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }

    func install(_ url: URL, script: String) throws {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func check(_ result: Int32) {
        precondition(result == 0, "chmod failed")
    }

    // MARK: Fakes

    private var cliScript: String {
        let c = control.path
        return """
        #!/bin/sh
        [ "$HOME" = '\(home.path)' ] || exit 90
        [ "$(/bin/pwd -P)" = '\(home.path)' ] || exit 91
        [ -z "$COPILOT_HOME$GH_TOKEN$GITHUB_TOKEN$COPILOT_GITHUB_TOKEN$ASKKEY_DEBUG_RUN_DIRECTORY" ] || exit 92
        [ "$COPILOT_OFFLINE" = true ] && [ -z "$COPILOT_AUTO_UPDATE" ] || exit 93
        printf '%s\\n' "$*" >> '\(c)/calls'
        if [ "$1" = --version ] && [ "$#" -eq 1 ]; then
          [ -f '\(c)/version-sleep' ] && exec /bin/sleep 20
          cat '\(c)/version'; exit 0
        fi
        [ "$1" = mcp ] || exit 64
        if [ "$3" = --help ] && [ "$#" -eq 3 ]; then
          help=$(cat '\(c)/help-mode')
          [ "$help" = fail ] && exit 1
          if [ "$help" = no-json ]; then printf 'Usage: copilot mcp %s [OPTIONS]\\n' "$2"; exit 0; fi
          [ "$2" = get ] || [ "$2" = list ] || exit 64
          cat "\(c)/$2-help"; exit 0
        fi
        if [ "$2" = list ] && [ "$3" = --json ]; then
          cat '\(c)/list'; exit 0
        fi
        [ "$2" = get ] && [ "$3" = askkey ] && [ "$4" = --json ] && [ "$#" -eq 4 ] || exit 64
        if [ -f '\(c)/get-edit' ]; then
          cat '\(c)/get-edit' > '\(configURL.path)'
          rm '\(c)/get-edit'
        fi
        ours=no
        [ -f '\(configURL.path)' ] && grep -Fq '\(helper.path)' '\(configURL.path)' && ours=yes
        case "$(cat '\(c)/get-mode')" in
          workspace) cat '\(c)/get-workspace'; exit 0;;
          disabled) cat '\(c)/get-disabled'; exit 0;;
          environment) cat '\(c)/get-environment'; exit 0;;
          invalid) cat '\(c)/get-invalid' >&2; exit 1;;
          garbage) printf 'askkey\\n  Type: local\\n'; exit 0;;
          other-failure) printf 'Error: unexpected\\n' >&2; exit 2;;
          sleep-when-ours) [ "$ours" = yes ] && exec /bin/sleep 20;;
          missing-when-ours) [ "$ours" = yes ] && { cat '\(c)/get-not-found' >&2; exit 1; };;
        esac
        if [ "$ours" = yes ]; then cat '\(c)/get-user'; exit 0; fi
        cat '\(c)/get-not-found' >&2
        exit 1
        """
    }

    private var helperScript: String {
        let c = control.path
        let health = try! JSONEncoder().encode(BrokerResponse.success(.health(
            BrokerHealth(version: BrokerProtocolVersion.current, status: "ok")
        )))
        return """
        #!/bin/sh
        mode=$(cat '\(c)/helper-mode')
        printf '%s\\n' "$*" >> '\(c)/helper-calls'
        if [ "$1" = mcp ]; then
          cat > '\(c)/requests'
          if [ "$mode" = edit-config ]; then
            printf '{"mcpServers": {"edited": {}}}\\n' > '\(configURL.path)'
            exit 1
          fi
          [ "$mode" = malformed ] && { printf '{}\\n'; exit 0; }
          [ "$mode" = nonzero ] && exit 1
          printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","serverInfo":{"name":"askkey","version":"\(AskKeyVersion.current)"}}}'
          printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"list_credentials"},{"name":"run"}]}}'
          exit 0
        fi
        if [ "$1" = health ]; then
          [ "$mode" = unhealthy ] && exit 1
          printf '%s\\n' '\(String(decoding: health, as: UTF8.self))'
          exit 0
        fi
        exit 64
        """
    }
}
