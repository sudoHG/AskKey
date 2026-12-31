import Foundation

extension JSONCValue {
    /// Object key order can change when Claude saves unrelated project history.
    var sortedMembers: JSONCValue {
        switch self {
        case .object(let members):
            return .object(members.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
                .map { ($0.key, $0.value.sortedMembers) })
        case .array(let values): return .array(values.map(\.sortedMembers))
        default: return self
        }
    }

    /// Ignore only settings that leave the launch and available tools intact.
    /// Compare every remaining member, including its exact scalar spelling.
    func matchesServer(_ expected: JSONCValue, optionalStdio: Bool = false) -> Bool {
        guard case .object(let members) = self else { return false }
        let effective = members.filter { member in
            switch (member.key, member.value) {
            case ("disabled", .bool(false)), ("enabled", .bool(true)), ("trust", .bool),
                 ("trusted", .bool), ("autoApprove", .bool):
                return false
            case ("timeout", .number(let seconds)):
                return !(Double(seconds).map { $0.isFinite && $0 > 0 } ?? false)
            case ("type", .string("stdio")) where optionalStdio:
                return false
            default: return true
            }
        }
        return JSONCValue.object(effective) == expected
    }

    static func stdioServer(_ helper: String) -> JSONCValue {
        .object([("command", .string(helper)), ("args", .array([.string("mcp")]))])
    }
}

extension CodexAskKeyTOML {
    /// Presence is checked separately so an unsupported spelling cannot be
    /// mistaken for an invitation to insert a new server.
    static func entryState(in text: String, helper: String, grok: Bool = false) throws -> CodexAskKeyEntryState {
        guard let entry = try askKey(in: text) else { return .unknown }
        if !entry.enabled { return .disabled }
        guard !entry.inline else { return .unknown }
        guard entry.command == helper, entry.args == ["mcp"] else { return .different }
        if grok && GrokUserTOML.askKeyTransport(in: text) != .stdio(command: helper, args: ["mcp"]) {
            return .different
        }
        let prefix = ["mcp_servers", "askkey"]
        for section in try sections(in: text) {
            let table = section.name?.parts ?? []
            if table.starts(with: prefix), table.count > 2,
               table[2] != "tools" || table.count > 4 { return .different }
            for line in lines(of: section.body, newline: section.newline) {
                let code = codePortion(line)
                guard let key = keyName(code), let parts = dottedParts(key) else { continue }
                let path = table + parts
                guard path.starts(with: prefix) else { continue }
                let field = Array(path.dropFirst(2))
                switch field {
                case ["command"], ["args"], ["enabled"], ["startup_timeout_sec"], ["tool_timeout_sec"],
                     ["startup_timeout_ms"], ["required"], ["default_tools_approval_mode"]:
                    continue
                case ["disabled"]:
                    if try scalarValue(code) != "false" { return .disabled }
                default:
                    guard field.count == 3, field[0] == "tools", field[2] == "approval_mode" else {
                        return .different
                    }
                }
            }
        }
        return .matching
    }
}
