import Foundation

/// A JSON or JSONC document parsed into a source map, so that one object
/// member can be inserted, replaced or removed while every other byte stays
/// as the user wrote it: member order, comments, trailing commas, indentation
/// and line endings (ADR 0016).
///
/// Strict JSON accepts neither comments nor trailing commas. JSONC accepts
/// `//` and `/* */` comments and trailing commas in objects and arrays. Both
/// reject duplicate keys, invalid UTF-8, unpaired surrogate escapes and
/// nesting deeper than `maximumDepth`. A leading UTF-8 byte order mark is
/// accepted and kept. A file that Ask Key only reads can allow unpaired
/// surrogate escapes, which programs write when they cut a string in the
/// middle of an emoji; each reads as U+FFFD.
struct JSONCDocument {
    enum Syntax: Sendable { case json, jsonc }

    enum Failure: Error, Equatable, Sendable {
        /// The bytes are not valid in the chosen syntax.
        case invalid
        /// An object has two members with the same key.
        case duplicateKey
        /// The root, or a value named by the path, is not an object.
        case notAnObject
        /// The path names no member.
        case memberMissing
        /// The edited text did not read back as exactly the intended change.
        case editFailed
    }

    static let maximumDepth = 256

    let bytes: Data
    let syntax: Syntax
    let root: Node

    init(_ bytes: Data, syntax: Syntax, allowsUnpairedSurrogates: Bool = false) throws {
        guard String(data: bytes, encoding: .utf8) != nil else { throw Failure.invalid }
        var parser = Parser(bytes: Array(bytes), allowsJSONC: syntax == .jsonc,
                            allowsUnpairedSurrogates: allowsUnpairedSurrogates)
        self.bytes = bytes
        self.syntax = syntax
        self.root = try parser.document()
    }

    /// The decoded value at `path`, or the root value for an empty path.
    func value(at path: [String]) -> JSONCValue? {
        node(at: path)?.value
    }

    func node(at path: [String]) -> Node? {
        var current = root
        for key in path {
            guard case .object(let object) = current.kind,
                  let member = object.member(key) else { return nil }
            current = member.value
        }
        return current
    }
}

extension JSONCDocument {
    /// One value and the byte range of its text, from its first byte to just
    /// after its last byte.
    struct Node: Sendable {
        enum Kind: Sendable {
            case object(Object)
            case array([Node])
            case scalar(JSONCValue)
        }

        let kind: Kind
        let range: Range<Int>

        var value: JSONCValue {
            switch kind {
            case .object(let object): return .object(object.members.map { ($0.key, $0.value.value) })
            case .array(let elements): return .array(elements.map(\.value))
            case .scalar(let value): return value
            }
        }
    }

    struct Object: Sendable {
        /// Offsets of the `{` and `}` bytes.
        let open: Int
        let close: Int
        let members: [Member]

        func member(_ key: String) -> Member? {
            members.first { JSONCValue.sameScalars($0.key, key) }
        }
    }

    struct Member: Sendable {
        let key: String
        let keyRange: Range<Int>
        let value: Node
        /// Offset of the comma after this member, including a trailing comma.
        let comma: Int?
    }
}

private struct Parser {
    let bytes: [UInt8]
    let allowsJSONC: Bool
    let allowsUnpairedSurrogates: Bool
    var index = 0
    var depth = 0

    init(bytes: [UInt8], allowsJSONC: Bool, allowsUnpairedSurrogates: Bool) {
        self.bytes = bytes
        self.allowsJSONC = allowsJSONC
        self.allowsUnpairedSurrogates = allowsUnpairedSurrogates
    }

    typealias Failure = JSONCDocument.Failure
    typealias Node = JSONCDocument.Node

    mutating func document() throws -> Node {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
        try skipTrivia()
        let root = try value()
        try skipTrivia()
        guard index == bytes.count else { throw Failure.invalid }
        return root
    }

    private func peek() throws -> UInt8 {
        guard index < bytes.count else { throw Failure.invalid }
        return bytes[index]
    }

    /// Whitespace, plus comments in JSONC. An unterminated block comment is
    /// invalid; a line comment ends at CR or LF.
    mutating func skipTrivia() throws {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            case UInt8(ascii: "/") where allowsJSONC:
                guard index + 1 < bytes.count else { throw Failure.invalid }
                if bytes[index + 1] == UInt8(ascii: "/") {
                    index += 2
                    while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D { index += 1 }
                } else if bytes[index + 1] == UInt8(ascii: "*") {
                    index += 2
                    while true {
                        guard index + 1 < bytes.count else { throw Failure.invalid }
                        if bytes[index] == UInt8(ascii: "*"), bytes[index + 1] == UInt8(ascii: "/") {
                            index += 2
                            break
                        }
                        index += 1
                    }
                } else {
                    throw Failure.invalid
                }
            default:
                return
            }
        }
    }

    mutating func value() throws -> Node {
        let start = index
        switch try peek() {
        case UInt8(ascii: "{"): return try object()
        case UInt8(ascii: "["): return try array()
        case UInt8(ascii: "\""):
            let string = try self.string()
            return Node(kind: .scalar(.string(string)), range: start..<index)
        case UInt8(ascii: "t"): return try literal("true", .bool(true))
        case UInt8(ascii: "f"): return try literal("false", .bool(false))
        case UInt8(ascii: "n"): return try literal("null", .null)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
        default: throw Failure.invalid
        }
    }

    private mutating func enter() throws {
        depth += 1
        guard depth <= JSONCDocument.maximumDepth else { throw Failure.invalid }
    }

    mutating func object() throws -> Node {
        try enter()
        defer { depth -= 1 }
        let open = index
        index += 1
        var members: [JSONCDocument.Member] = []
        // Swift string equality is canonical equivalence, so this also rejects
        // keys that other readers may treat as distinct. Rejecting is safe.
        var seen = Set<String>()
        try skipTrivia()
        while try peek() != UInt8(ascii: "}") {
            guard try peek() == UInt8(ascii: "\"") else { throw Failure.invalid }
            let keyStart = index
            let key = try string()
            let keyRange = keyStart..<index
            guard seen.insert(key).inserted else { throw Failure.duplicateKey }
            try skipTrivia()
            guard try peek() == UInt8(ascii: ":") else { throw Failure.invalid }
            index += 1
            try skipTrivia()
            let member = try value()
            try skipTrivia()
            if try peek() == UInt8(ascii: ",") {
                members.append(.init(key: key, keyRange: keyRange, value: member, comma: index))
                index += 1
                try skipTrivia()
                if try peek() == UInt8(ascii: "}"), !allowsJSONC { throw Failure.invalid }
            } else {
                members.append(.init(key: key, keyRange: keyRange, value: member, comma: nil))
                guard try peek() == UInt8(ascii: "}") else { throw Failure.invalid }
            }
        }
        let close = index
        index += 1
        return Node(kind: .object(.init(open: open, close: close, members: members)), range: open..<index)
    }

    mutating func array() throws -> Node {
        try enter()
        defer { depth -= 1 }
        let open = index
        index += 1
        var elements: [Node] = []
        try skipTrivia()
        while try peek() != UInt8(ascii: "]") {
            elements.append(try value())
            try skipTrivia()
            if try peek() == UInt8(ascii: ",") {
                index += 1
                try skipTrivia()
                if try peek() == UInt8(ascii: "]"), !allowsJSONC { throw Failure.invalid }
            } else {
                guard try peek() == UInt8(ascii: "]") else { throw Failure.invalid }
            }
        }
        index += 1
        return Node(kind: .array(elements), range: open..<index)
    }

    mutating func literal(_ text: String, _ value: JSONCValue) throws -> Node {
        let start = index
        let expected = Array(text.utf8)
        guard bytes.count - index >= expected.count,
              bytes[index..<index + expected.count].elementsEqual(expected) else { throw Failure.invalid }
        index += expected.count
        return Node(kind: .scalar(value), range: start..<index)
    }

    mutating func number() throws -> Node {
        let start = index
        func isDigit(_ offset: Int) -> Bool {
            offset < bytes.count && (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[offset])
        }
        if bytes[index] == UInt8(ascii: "-") { index += 1 }
        guard isDigit(index) else { throw Failure.invalid }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
        } else {
            while isDigit(index) { index += 1 }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            guard isDigit(index) else { throw Failure.invalid }
            while isDigit(index) { index += 1 }
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            guard isDigit(index) else { throw Failure.invalid }
            while isDigit(index) { index += 1 }
        }
        let literal = String(decoding: bytes[start..<index], as: UTF8.self)
        return Node(kind: .scalar(.number(literal)), range: start..<index)
    }

    mutating func string() throws -> String {
        index += 1
        var decoded: [UInt8] = []
        while true {
            let byte = try peek()
            index += 1
            switch byte {
            case UInt8(ascii: "\""):
                guard let string = String(bytes: decoded, encoding: .utf8) else { throw Failure.invalid }
                return string
            case 0..<0x20:
                throw Failure.invalid
            case UInt8(ascii: "\\"):
                let escape = try peek()
                index += 1
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): decoded.append(escape)
                case UInt8(ascii: "b"): decoded.append(0x08)
                case UInt8(ascii: "f"): decoded.append(0x0C)
                case UInt8(ascii: "n"): decoded.append(0x0A)
                case UInt8(ascii: "r"): decoded.append(0x0D)
                case UInt8(ascii: "t"): decoded.append(0x09)
                case UInt8(ascii: "u"): decoded.append(contentsOf: try unicodeEscape())
                default: throw Failure.invalid
                }
            default:
                decoded.append(byte)
            }
        }
    }

    /// Decodes the hex digits after `\u`, combining a surrogate pair.
    private mutating func unicodeEscape() throws -> [UInt8] {
        var code = try hexQuad()
        if (0xD800...0xDBFF).contains(code) {
            let next = index
            guard bytes.count - index >= 2, bytes[index] == UInt8(ascii: "\\"),
                  bytes[index + 1] == UInt8(ascii: "u") else { return try unpairedSurrogate() }
            index += 2
            let low = try hexQuad()
            guard (0xDC00...0xDFFF).contains(low) else {
                index = next
                return try unpairedSurrogate()
            }
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
        } else if (0xDC00...0xDFFF).contains(code) {
            return try unpairedSurrogate()
        }
        guard let scalar = Unicode.Scalar(code) else { throw Failure.invalid }
        return Array(String(Character(scalar)).utf8)
    }

    private func unpairedSurrogate() throws -> [UInt8] {
        guard allowsUnpairedSurrogates else { throw Failure.invalid }
        return Array("\u{FFFD}".utf8)
    }

    private mutating func hexQuad() throws -> UInt32 {
        guard bytes.count - index >= 4 else { throw Failure.invalid }
        var value: UInt32 = 0
        for byte in bytes[index..<index + 4] {
            let digit: UInt8
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
            default: throw Failure.invalid
            }
            value = value << 4 | UInt32(digit)
        }
        index += 4
        return value
    }
}
