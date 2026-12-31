import Foundation

/// OpenCode's global configuration files and the choice of the one Ask Key
/// edits (ADR 0016). OpenCode loads and merges both `opencode.json` and
/// `opencode.jsonc` (the latter wins), and reads both as JSONC.
///
/// Ask Key edits whichever exists, and creates `opencode.json` when neither
/// does. When both exist it edits the one that has an `mcp` member, so the
/// other cannot hold an `askkey` entry, and stops when both or neither do.
/// The legacy `config.json`, which OpenCode also loads, is only read to
/// decide whether OpenCode may load the files. Project, system and managed
/// configuration are never read or written.
struct OpenCodeConfigFiles: Sendable {
    struct Target: Sendable {
        let file: URL
        let writer: ClientConfigFileWriter
        /// The file as it is now, or nil when Ask Key would create it.
        let snapshot: ClientConfigFileWriter.Snapshot?
    }

    let jsonURL: URL
    let jsoncURL: URL
    let json: ClientConfigFileWriter
    let jsonc: ClientConfigFileWriter
    /// The legacy global file; read, never written.
    let legacy: ClientConfigFileWriter

    init(directory: URL, backupDirectory: URL) {
        jsonURL = directory.appendingPathComponent("opencode.json")
        jsoncURL = directory.appendingPathComponent("opencode.jsonc")
        json = ClientConfigFileWriter(fileURL: jsonURL, backupDirectory: backupDirectory, name: "opencode-json")
        jsonc = ClientConfigFileWriter(fileURL: jsoncURL, backupDirectory: backupDirectory, name: "opencode-jsonc")
        legacy = ClientConfigFileWriter(fileURL: directory.appendingPathComponent("config.json"),
                                        backupDirectory: backupDirectory, name: "opencode-config-json")
    }

    /// Whether OpenCode can load the global files without changing them. It
    /// stamps `$schema` into every loaded file that lacks a top-level one, so
    /// each existing file must already have it. A file that cannot be read
    /// safely counts as one OpenCode might change.
    func loadLeavesFilesUnchanged() -> Bool {
        for writer in [json, jsonc, legacy] {
            let snapshot: ClientConfigFileWriter.Snapshot?
            do { snapshot = try writer.read() } catch { return false }
            if let snapshot, !OpenCodeMCPEntry.hasSchema(snapshot.bytes) { return false }
        }
        return true
    }

    func target() throws -> Target {
        try checkLegacy(read(legacy))
        return try target(jsonSnapshot: read(json), jsoncSnapshot: read(jsonc))
    }

    func checkLegacy(_ snapshot: ClientConfigFileWriter.Snapshot?) throws {
        // Even an identical legacy entry can override the selected file.
        guard try OpenCodeMCPEntry(helperPath: "").inspect(snapshot?.bytes).state == .absent else {
            throw OpenCodeMCPError.conflictingEntry
        }
    }

    func target(jsonSnapshot: ClientConfigFileWriter.Snapshot?,
                jsoncSnapshot: ClientConfigFileWriter.Snapshot?) throws -> Target {
        switch (jsonSnapshot, jsoncSnapshot) {
        case (nil, nil): return Target(file: jsonURL, writer: json, snapshot: nil)
        case (let snapshot?, nil): return Target(file: jsonURL, writer: json, snapshot: snapshot)
        case (nil, let snapshot?): return Target(file: jsoncURL, writer: jsonc, snapshot: snapshot)
        case (let jsonFile?, let jsoncFile?):
            switch (try OpenCodeMCPEntry.hasMCPMember(jsonFile.bytes),
                    try OpenCodeMCPEntry.hasMCPMember(jsoncFile.bytes)) {
            case (true, false): return Target(file: jsonURL, writer: json, snapshot: jsonFile)
            case (false, true): return Target(file: jsoncURL, writer: jsonc, snapshot: jsoncFile)
            default: throw OpenCodeMCPError.ambiguousConfiguration
            }
        }
    }

    private func read(_ writer: ClientConfigFileWriter) throws -> ClientConfigFileWriter.Snapshot? {
        do { return try writer.read() } catch { throw OpenCodeMCPError(error) }
    }
}
