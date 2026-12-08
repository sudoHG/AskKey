import Foundation

/// Ask Key's member `mcpServers.askkey` of `~/.gemini/config/mcp_config.json`,
/// read and edited as strict JSON because agy refuses comments (ADR 0016).
///
/// The entry is Ask Key's only when the whole member is
/// `{"command": "<helper>", "args": ["mcp"]}`; `"disabled": false` is the
/// default and is accepted. `"disabled": true` and any other member (`env`,
/// `cwd`, `disabledTools`, `url`, …) make it someone else's entry.
struct AntigravityMCPEntry: Sendable {
    static let path = ["mcpServers", "askkey"]

    let helperPath: String

    var value: JSONCValue {
        .object([("command", .string(helperPath)), ("args", .array([.string("mcp")]))])
    }

    /// The entry's state in `bytes`, or `absent` when there is no file.
    func state(of bytes: Data?) throws -> AntigravityMCPPlan.State {
        guard let bytes else { return .absent }
        let document = try Self.document(bytes)
        guard case .object = document.root.kind else { throw AntigravityMCPError.invalidConfiguration }
        guard let servers = document.value(at: ["mcpServers"]) else { return .absent }
        guard case .object = servers else { throw AntigravityMCPError.invalidConfiguration }
        guard let entry = servers["askkey"] else { return .absent }
        guard case .object(let members) = entry else { return .different }
        if entry["disabled"] == .bool(true) { return .disabled }
        let effective = members.filter { !(JSONCValue.sameScalars($0.key, "disabled") && $0.value == .bool(false)) }
        return .object(effective) == value ? .matching : .different
    }

    /// The file with Ask Key's entry added; a new file when there is none.
    func inserting(into bytes: Data?) throws -> Data {
        guard let bytes else {
            let document = JSONCValue.object([("mcpServers", .object([("askkey", value)]))])
            return Data((document.rendered(multiline: true, indent: "", unit: "  ", newline: "\n") + "\n").utf8)
        }
        return try Self.editing { try Self.document(bytes).setting(value, at: Self.path) }
    }

    /// The file without Ask Key's entry; every other byte is kept.
    func removing(from bytes: Data) throws -> Data {
        try Self.editing { try Self.document(bytes).removing(at: Self.path) }
    }

    /// Readback for a write that adds the entry.
    func requireMatching(_ bytes: Data) throws {
        guard try state(of: bytes) == .matching else { throw AntigravityMCPError.verificationFailed("readback") }
    }

    /// Readback for a write that removes the entry.
    func requireAbsent(_ bytes: Data) throws {
        guard try state(of: bytes) == .absent else { throw AntigravityMCPError.verificationFailed("readback") }
    }

    private static func document(_ bytes: Data) throws -> JSONCDocument {
        do { return try JSONCDocument(bytes, syntax: .json) }
        catch { throw AntigravityMCPError.invalidConfiguration }
    }

    private static func editing(_ edit: () throws -> Data) throws -> Data {
        do { return try edit() }
        catch let error as AntigravityMCPError { throw error }
        catch JSONCDocument.Failure.editFailed { throw AntigravityMCPError.writeFailed }
        catch { throw AntigravityMCPError.invalidConfiguration }
    }
}
