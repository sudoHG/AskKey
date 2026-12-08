import Foundation

/// A decoded JSON value, as read from a `JSONCDocument` or as Ask Key wants to
/// write it. Objects keep their member order for rendering. Equality ignores
/// member order, compares strings and keys scalar by scalar (never by
/// canonical equivalence), and compares numbers by value.
indirect enum JSONCValue: Equatable, Sendable {
    case object([(key: String, value: JSONCValue)])
    case array([JSONCValue])
    case string(String)
    /// The literal text of a JSON number, for example `3` or `1.5e3`.
    case number(String)
    case bool(Bool)
    case null

    static func integer(_ value: Int) -> JSONCValue { .number(String(value)) }

    /// The value of `key` when this is an object.
    subscript(key: String) -> JSONCValue? {
        guard case .object(let members) = self else { return nil }
        return members.first { Self.sameScalars($0.key, key) }?.value
    }

    static func == (lhs: JSONCValue, rhs: JSONCValue) -> Bool {
        switch (lhs, rhs) {
        case let (.object(left), .object(right)):
            guard left.count == right.count else { return false }
            return left.allSatisfy { member in
                right.contains { sameScalars($0.key, member.key) && $0.value == member.value }
            }
        case let (.array(left), .array(right)):
            return left == right
        case let (.string(left), .string(right)):
            return sameScalars(left, right)
        case let (.number(left), .number(right)):
            if left == right { return true }
            guard let leftValue = Decimal(string: left, locale: Locale(identifier: "en_US_POSIX")),
                  let rightValue = Decimal(string: right, locale: Locale(identifier: "en_US_POSIX")) else {
                return false
            }
            return leftValue == rightValue
        case let (.bool(left), .bool(right)):
            return left == right
        case (.null, .null):
            return true
        default:
            return false
        }
    }

    static func sameScalars(_ lhs: String, _ rhs: String) -> Bool {
        lhs.unicodeScalars.elementsEqual(rhs.unicodeScalars)
    }

    /// This value with the member at `path` set to `value`, creating missing
    /// objects along the path. Used to check an edit's readback.
    func setting(_ value: JSONCValue, at path: ArraySlice<String>) -> JSONCValue? {
        guard let key = path.first else { return value }
        guard case .object(var members) = self else { return nil }
        if let index = members.firstIndex(where: { Self.sameScalars($0.key, key) }) {
            guard let child = members[index].value.setting(value, at: path.dropFirst()) else { return nil }
            members[index].value = child
        } else {
            guard let child = JSONCValue.object([]).setting(value, at: path.dropFirst()) else { return nil }
            members.append((key, child))
        }
        return .object(members)
    }

    /// This value without the member at `path`, or nil if it has none.
    func removing(at path: ArraySlice<String>) -> JSONCValue? {
        guard let key = path.first, case .object(var members) = self,
              let index = members.firstIndex(where: { Self.sameScalars($0.key, key) }) else { return nil }
        if path.count == 1 {
            members.remove(at: index)
        } else {
            guard let child = members[index].value.removing(at: path.dropFirst()) else { return nil }
            members[index].value = child
        }
        return .object(members)
    }

    /// JSON text for this value. Multi-line output puts each element on its
    /// own line, indented by `unit` per level below `indent`.
    func rendered(multiline: Bool, indent: String, unit: String, newline: String) -> String {
        switch self {
        case .object(let members):
            let elements = members.map { member in
                Self.quoted(member.key) + ": "
                    + member.value.rendered(multiline: multiline, indent: indent + unit, unit: unit, newline: newline)
            }
            return Self.joined(elements, open: "{", close: "}", multiline: multiline,
                               indent: indent, unit: unit, newline: newline)
        case .array(let values):
            let elements = values.map {
                $0.rendered(multiline: multiline, indent: indent + unit, unit: unit, newline: newline)
            }
            return Self.joined(elements, open: "[", close: "]", multiline: multiline,
                               indent: indent, unit: unit, newline: newline)
        case .string(let string): return Self.quoted(string)
        case .number(let literal): return literal
        case .bool(let value): return value ? "true" : "false"
        case .null: return "null"
        }
    }

    private static func joined(_ elements: [String], open: String, close: String, multiline: Bool,
                               indent: String, unit: String, newline: String) -> String {
        if elements.isEmpty { return open + close }
        guard multiline else { return open + elements.joined(separator: ", ") + close }
        let inner = indent + unit
        return open + newline + elements.map { inner + $0 }.joined(separator: "," + newline)
            + newline + indent + close
    }

    static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            case let control where control.value < 0x20:
                result += String(format: "\\u%04x", control.value)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}
