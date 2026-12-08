import Foundation

/// OpenCode's global configuration files and the choice of the one Ask Key
/// edits (ADR 0016). OpenCode loads and merges both `opencode.json` and
/// `opencode.jsonc` (the latter wins), and reads both as JSONC.
///
/// Ask Key edits whichever exists, and creates `opencode.json` when neither
/// does. When both exist it edits the one that has an `mcp` member, so the
/// other cannot hold an `askkey` entry, and stops when both or neither do.
/// Project, system and managed configuration are never read or written.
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

    init(directory: URL, backupDirectory: URL) {
        jsonURL = directory.appendingPathComponent("opencode.json")
        jsoncURL = directory.appendingPathComponent("opencode.jsonc")
        json = ClientConfigFileWriter(fileURL: jsonURL, backupDirectory: backupDirectory, name: "opencode-json")
        jsonc = ClientConfigFileWriter(fileURL: jsoncURL, backupDirectory: backupDirectory, name: "opencode-jsonc")
    }

    func target() throws -> Target {
        let jsonSnapshot = try read(json)
        let jsoncSnapshot = try read(jsonc)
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
