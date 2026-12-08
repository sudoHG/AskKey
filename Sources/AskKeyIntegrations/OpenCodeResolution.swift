import Foundation

/// What OpenCode resolved for `askkey`, taken from the output of
/// `opencode debug config --pure` (ADR 0016).
///
/// That output is the user's whole resolved configuration, including
/// provider keys and other servers' settings. It is parsed here, in memory,
/// and only this value leaves: no part of the output is kept, logged or put
/// in an error.
///
/// OpenCode 1.19.6 prints a V2 entry `mcp.servers.askkey` as `mcp.askkey`
/// with `"enabled": true` added, prints a V1 entry as written, and turns
/// `"disabled": true` into `"enabled": false`. The resolved configuration
/// includes system and managed settings, so a different or disabled entry
/// there means that a higher-precedence source overrides Ask Key's.
enum OpenCodeResolution: Equatable, Sendable {
    /// `askkey` resolves to exactly the entry Ask Key writes, enabled.
    case matching
    /// The resolved configuration has no `askkey` server.
    case missing
    /// `askkey` resolves to another entry, or is disabled.
    case overridden
    /// The output is not a JSON object with an object `mcp`.
    case unreadable

    init(output: Data, expected: JSONCValue) {
        guard let document = try? JSONCDocument(output, syntax: .json),
              case .object = document.root.kind else {
            self = .unreadable
            return
        }
        guard let mcp = document.value(at: ["mcp"]) else {
            self = .missing
            return
        }
        guard case .object = mcp else {
            self = .unreadable
            return
        }
        // A later version may print the V2 position as written; either
        // position counts, but not both.
        var entries: [JSONCValue] = []
        if let flat = mcp["askkey"] { entries.append(flat) }
        if let servers = mcp["servers"], case .object = servers, let nested = servers["askkey"] {
            entries.append(nested)
        }
        guard let entry = entries.first else {
            self = .missing
            return
        }
        guard entries.count == 1, case .object(let members) = entry else {
            self = .overridden
            return
        }
        let effective = members.filter {
            !(JSONCValue.sameScalars($0.key, "enabled") && $0.value == .bool(true))
        }
        self = JSONCValue.object(effective) == expected ? .matching : .overridden
    }
}
