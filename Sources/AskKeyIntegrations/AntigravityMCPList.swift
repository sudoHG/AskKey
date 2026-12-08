import Foundation

/// The table `agy mcp list` prints; agy 1.5.25 has no JSON output. It lists
/// the configured servers without starting them, one row per server, in
/// columns padded with spaces:
///
///     NAME     TYPE   STATUS    COMMAND/URL
///     askkey   stdio  enabled   /Applications/Ask Key.app/Contents/Helpers/askkey mcp
///     off      stdio  disabled  /usr/bin/true
///     remote   http   enabled   https://example.com/mcp
///
/// With no servers it prints `No MCP servers configured.` instead.
enum AntigravityMCPList {
    struct Row: Equatable, Sendable {
        let name: String
        let type: String
        let status: String
        let commandLine: String
    }

    static let empty = "No MCP servers configured."
    private static let columns = ["NAME", "TYPE", "STATUS", "COMMAND/URL"]

    /// The rows, or nil when the output is not this table.
    static func rows(_ output: String) -> [Row]? {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        if lines == [empty] { return [] }
        guard let header = lines.first,
              header.split(separator: " ", omittingEmptySubsequences: true).map(String.init) == columns else {
            return nil
        }
        // Columns are aligned by code point, as Go's tabwriter counts them.
        let scalars = Array(header.unicodeScalars)
        var starts: [Int] = []
        for column in columns {
            let target = Array(column.unicodeScalars)
            let from = starts.last.map { $0 + 1 } ?? 0
            guard let start = (from...max(from, scalars.count - target.count)).first(where: {
                $0 + target.count <= scalars.count && Array(scalars[$0..<$0 + target.count]) == target
            }) else { return nil }
            starts.append(start)
        }
        guard starts[0] == 0 else { return nil }
        var rows: [Row] = []
        for line in lines.dropFirst() {
            let cells = Array(line.unicodeScalars)
            guard cells.count > starts[3],
                  starts.dropFirst().allSatisfy({ cells[$0 - 1] == " " && cells[$0] != " " }) else { return nil }
            func cell(_ range: Range<Int>) -> String {
                var text = String.UnicodeScalarView(cells[range])
                while text.last == " " { text.removeLast() }
                return String(text)
            }
            rows.append(Row(
                name: cell(0..<starts[1]), type: cell(starts[1]..<starts[2]),
                status: cell(starts[2]..<starts[3]), commandLine: cell(starts[3]..<cells.count)
            ))
        }
        return rows
    }
}
