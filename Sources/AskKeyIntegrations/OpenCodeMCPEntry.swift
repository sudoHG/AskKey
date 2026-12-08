import Foundation

/// Ask Key's entry in OpenCode's global configuration, read and edited as
/// JSONC (ADR 0016). Ask Key writes the V2 shape `mcp.servers.askkey`; a V1
/// `mcp.askkey` that the user wrote is inspected and removed the same way.
///
/// The entry is Ask Key's only when the whole member is
/// `{"type": "local", "command": ["<helper>", "mcp"]}`. The defaults
/// `"enabled": true` and `"disabled": false` are accepted in either shape, as
/// OpenCode accepts both keys in both. `"enabled": false` or
/// `"disabled": true` disable it; anything else (`environment`, `cwd`,
/// `timeout`, another command) makes it someone else's entry.
struct OpenCodeMCPEntry: Sendable {
    enum Shape: Equatable, Sendable {
        case v1, v2

        var path: [String] { self == .v1 ? ["mcp", "askkey"] : ["mcp", "servers", "askkey"] }
    }

    struct Inspection: Equatable, Sendable {
        let state: OpenCodeMCPPlan.State
        /// Where the entry is, when there is exactly one.
        let shape: Shape?
    }

    static let schema = "https://opencode.ai/config.json"

    let helperPath: String

    var value: JSONCValue {
        .object([("type", .string("local")), ("command", .array([.string(helperPath), .string("mcp")]))])
    }

    /// The entry in `bytes`, or `absent` when there is no file.
    func inspect(_ bytes: Data?) throws -> Inspection {
        guard let bytes else { return Inspection(state: .absent, shape: nil) }
        let document = try Self.document(bytes)
        guard case .object = document.root.kind else { throw OpenCodeMCPError.invalidConfiguration }
        guard let mcp = document.value(at: ["mcp"]) else { return Inspection(state: .absent, shape: nil) }
        guard case .object = mcp else { throw OpenCodeMCPError.invalidConfiguration }
        if let servers = mcp["servers"] {
            guard case .object = servers else { throw OpenCodeMCPError.invalidConfiguration }
        }
        switch (mcp["askkey"], mcp["servers"]?["askkey"]) {
        case (nil, nil): return Inspection(state: .absent, shape: nil)
        case (.some, .some): return Inspection(state: .duplicate, shape: nil)
        case (let entry?, nil): return Inspection(state: state(of: entry), shape: .v1)
        case (nil, let entry?): return Inspection(state: state(of: entry), shape: .v2)
        }
    }

    private func state(of entry: JSONCValue) -> OpenCodeMCPPlan.State {
        guard case .object(let members) = entry else { return .different }
        if entry["enabled"] == .bool(false) || entry["disabled"] == .bool(true) { return .disabled }
        let effective = members.filter { member in
            !(JSONCValue.sameScalars(member.key, "enabled") && member.value == .bool(true))
                && !(JSONCValue.sameScalars(member.key, "disabled") && member.value == .bool(false))
        }
        return .object(effective) == value ? .matching : .different
    }

    /// Whether the file has an `mcp` member, which decides the file to edit
    /// when both `opencode.json` and `opencode.jsonc` exist.
    static func hasMCPMember(_ bytes: Data) throws -> Bool {
        let document = try document(bytes)
        guard case .object = document.root.kind else { throw OpenCodeMCPError.invalidConfiguration }
        return document.value(at: ["mcp"]) != nil
    }

    /// The file with Ask Key's V2 entry added; a new file when there is none.
    /// A new file starts with `$schema`, which OpenCode would otherwise stamp
    /// into it the first time it loads it.
    func inserting(into bytes: Data?) throws -> Data {
        guard let bytes else {
            let document = JSONCValue.object([
                ("$schema", .string(Self.schema)),
                ("mcp", .object([("servers", .object([("askkey", value)]))])),
            ])
            return Data((document.rendered(multiline: true, indent: "", unit: "  ", newline: "\n") + "\n").utf8)
        }
        return try Self.editing { try Self.document(bytes).setting(value, at: Shape.v2.path) }
    }

    /// The file without Ask Key's entry at `shape`; every other byte is kept.
    func removing(_ shape: Shape, from bytes: Data) throws -> Data {
        try Self.editing { try Self.document(bytes).removing(at: shape.path) }
    }

    /// Readback for a write that adds the entry.
    func requireMatching(_ bytes: Data) throws {
        guard try inspect(bytes) == Inspection(state: .matching, shape: .v2) else {
            throw OpenCodeMCPError.verificationFailed("readback")
        }
    }

    /// Readback for a write that removes the entry.
    func requireAbsent(_ bytes: Data) throws {
        guard try inspect(bytes).state == .absent else { throw OpenCodeMCPError.verificationFailed("readback") }
    }

    /// Whether the file is a JSONC object with a top-level `$schema`, which
    /// OpenCode leaves as it is when it loads the file.
    static func hasSchema(_ bytes: Data) -> Bool {
        guard let document = try? JSONCDocument(bytes, syntax: .jsonc), case .object = document.root.kind else {
            return false
        }
        return document.value(at: ["$schema"]) != nil
    }

    /// The file as OpenCode 1.19 rewrites it in place when it loads a
    /// configuration without `$schema`: it replaces the leading blanks and
    /// the opening brace with `{` LF two spaces `"$schema": "<url>",`. Nil
    /// when OpenCode leaves the bytes as they are, because the file has
    /// `$schema` or does not start with `{`.
    static func schemaStamped(_ bytes: Data) -> Data? {
        guard let document = try? JSONCDocument(bytes, syntax: .jsonc),
              case .object = document.root.kind, document.value(at: ["$schema"]) == nil else { return nil }
        var start = bytes.startIndex
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { start += 3 }
        while start < bytes.endIndex, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[start]) { start += 1 }
        guard start < bytes.endIndex, bytes[start] == UInt8(ascii: "{") else { return nil }
        return Data("{\n  \"$schema\": \"\(schema)\",".utf8) + bytes[(start + 1)...]
    }

    private static func document(_ bytes: Data) throws -> JSONCDocument {
        do { return try JSONCDocument(bytes, syntax: .jsonc) }
        catch { throw OpenCodeMCPError.invalidConfiguration }
    }

    private static func editing(_ edit: () throws -> Data) throws -> Data {
        do { return try edit() }
        catch let error as OpenCodeMCPError { throw error }
        catch JSONCDocument.Failure.editFailed { throw OpenCodeMCPError.writeFailed }
        catch { throw OpenCodeMCPError.invalidConfiguration }
    }
}
