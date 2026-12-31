import Foundation

/// The user file `~/.copilot/mcp-config.json` and the `disabledMcpServers`
/// list in `~/.copilot/settings.json`. Copilot reads both as JSONC.
extension CopilotMCPAdapter {
    enum FileEntry: Equatable { case absent, matching, different }

    struct FileState {
        let snapshot: ClientConfigFileWriter.Snapshot?
        let document: JSONCDocument?
        let entry: FileEntry
    }

    struct Inspection {
        let file: FileState
        let state: CopilotMCPPlan.State
    }

    var writer: ClientConfigFileWriter {
        ClientConfigFileWriter(fileURL: configURL, backupDirectory: backupDirectory, name: "copilot-mcp")
    }

    /// The member `copilot mcp add askkey -- <helper> mcp` writes, in its order.
    var ownedMember: JSONCValue {
        .object([
            ("tools", .array([.string("*")])),
            ("type", .string("local")),
            ("command", .string(helperURL.path)),
            ("args", .array([.string("mcp")])),
        ])
    }

    /// The file, then the settings, then (with the CLI) Copilot's own answer.
    /// The returned snapshot binds a later write to what was inspected.
    func inspect(_ surface: Surface) throws -> Inspection {
        let file = try readFile()
        if file.entry == .different { return Inspection(file: file, state: .different) }
        if try isDisabledInSettings() { return Inspection(file: file, state: .disabled) }
        guard let cli = surface.cli else {
            return Inspection(file: file, state: file.entry == .matching ? .matching : .absent)
        }
        let state: CopilotMCPPlan.State
        switch (file.entry, try clientView(cli)) {
        case (_, .overridden): state = .overridden
        case (_, .disabled): state = .disabled
        case (.absent, .absent): state = .absent
        // Without a readable answer, a write could hide a conflict.
        case (.absent, .unreadable): throw CopilotMCPError.invalidConfiguration
        // Copilot sees an entry the user file does not have.
        case (.absent, _): state = .different
        // The file holds Ask Key's entry; verification reports what Copilot sees.
        default: state = .matching
        }
        return Inspection(file: file, state: state)
    }

    func readFile() throws -> FileState {
        let snapshot: ClientConfigFileWriter.Snapshot?
        do { snapshot = try writer.read() } catch { throw Self.mapped(error) }
        guard let snapshot else { return FileState(snapshot: nil, document: nil, entry: .absent) }
        let document: JSONCDocument
        do { document = try JSONCDocument(snapshot.bytes, syntax: .jsonc) } catch {
            throw CopilotMCPError.invalidConfiguration
        }
        return FileState(snapshot: snapshot, document: document, entry: try entry(in: document))
    }

    func entry(in document: JSONCDocument) throws -> FileEntry {
        guard case .object = document.root.kind else { throw CopilotMCPError.invalidConfiguration }
        guard let servers = document.value(at: ["mcpServers"]) else { return .absent }
        guard case .object = servers else { throw CopilotMCPError.invalidConfiguration }
        guard let entry = servers["askkey"] else { return .absent }
        return isOwned(entry) ? .matching : .different
    }

    /// Exactly Ask Key's member. `type` may use either name Copilot documents
    /// for a local server; any other member, such as `env`, `cwd`, a tool
    /// filter or `disabled`, makes it someone else's entry.
    func isOwned(_ entry: JSONCValue) -> Bool {
        guard case .object(let members) = entry, members.count == 4,
              entry["type"] == .string("local") || entry["type"] == .string("stdio") else { return false }
        return entry["command"] == .string(helperURL.path)
            && entry["args"] == .array([.string("mcp")])
            && entry["tools"] == .array([.string("*")])
    }

    /// `copilot mcp disable` lists the name in `settings.json`; Copilot does
    /// not read `disabledMcpServers` from `config.json`.
    func isDisabledInSettings() throws -> Bool {
        let file: ClientConfigFileIO.RegularFile
        do {
            file = try ClientConfigFileIO.readRegularFile(settingsURL, maximumBytes: writer.maximumBytes)
        } catch ClientConfigFileIO.Failure.notFound {
            return false
        } catch {
            throw CopilotMCPError.unsafeConfiguration
        }
        return try Self.isDisabled(in: file.bytes)
    }

    static func isDisabled(in bytes: Data) throws -> Bool {
        guard let document = try? JSONCDocument(bytes, syntax: .jsonc),
              case .object = document.root.kind else { throw CopilotMCPError.invalidConfiguration }
        switch document.value(at: ["disabledMcpServers"]) {
        case nil, .null?:
            return false
        case .array(let names)?:
            guard names.allSatisfy({ if case .string = $0 { return true } else { return false } }) else {
                throw CopilotMCPError.invalidConfiguration
            }
            return names.contains(.string("askkey"))
        default:
            throw CopilotMCPError.invalidConfiguration
        }
    }

    /// Inserts the member into the existing file, or creates the file the way
    /// Copilot CLI lays it out.
    func write(adding file: FileState) throws -> ClientConfigFileWriter.Receipt {
        let replacement: Data
        if let document = file.document {
            do { replacement = try document.setting(ownedMember, at: ["mcpServers", "askkey"]) } catch {
                throw CopilotMCPError.invalidConfiguration
            }
        } else {
            let root = JSONCValue.object([("mcpServers", .object([("askkey", ownedMember)]))])
            replacement = Data((root.rendered(multiline: true, indent: "", unit: "  ", newline: "\n") + "\n").utf8)
        }
        return try commit(replacement, expecting: file.snapshot, readsBack: .matching)
    }

    /// Removes the member and its separator; an emptied `mcpServers` stays.
    func write(removingFrom file: FileState) throws -> ClientConfigFileWriter.Receipt {
        guard let document = file.document else { throw CopilotMCPError.configurationChanged }
        let replacement: Data
        do { replacement = try document.removing(at: ["mcpServers", "askkey"]) } catch {
            throw CopilotMCPError.invalidConfiguration
        }
        return try commit(replacement, expecting: file.snapshot, readsBack: .absent)
    }

    private func commit(
        _ replacement: Data, expecting snapshot: ClientConfigFileWriter.Snapshot?, readsBack expected: FileEntry
    ) throws -> ClientConfigFileWriter.Receipt {
        do {
            return try writer.write(replacement, expecting: snapshot) { bytes in
                guard try entry(in: JSONCDocument(bytes, syntax: .jsonc)) == expected else {
                    throw CopilotMCPError.writeFailed
                }
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    static func mapped(_ error: Error) -> Error {
        guard let failure = error as? ClientConfigFileWriter.Failure else { return error }
        switch failure {
        case .unsafeFile, .unsafeDirectory, .unsafeBackupDirectory, .fileTooLarge:
            return CopilotMCPError.unsafeConfiguration
        case .concurrentModification:
            return CopilotMCPError.configurationChanged
        case .interveningWriter(let preserved):
            return CopilotMCPError.interveningWriter(preserved: preserved, backup: nil)
        case .backupFailed, .writeFailed, .readbackFailed:
            return CopilotMCPError.writeFailed
        case .restoreFailed:
            return CopilotMCPError.restoreFailed(backup: nil)
        case .failedKeepingBackup(.interveningWriter(let preserved), let backup):
            return CopilotMCPError.interveningWriter(preserved: preserved, backup: backup)
        case .failedKeepingBackup(_, let backup):
            return CopilotMCPError.restoreFailed(backup: backup)
        }
    }
}
