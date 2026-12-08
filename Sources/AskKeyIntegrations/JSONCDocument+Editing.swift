import Foundation

/// Source-range edits of one object member. Inserted text follows the
/// siblings' indentation and the file's line endings, and keeps a trailing
/// comma style. Every byte outside the edited member, its separating comma
/// and the blank space that laid it out is left unchanged. Each result is
/// parsed again with the same syntax and must hold exactly the intended
/// change, or the edit fails.
extension JSONCDocument {
    /// Sets the member at `path` to `value`. An existing member's value is
    /// replaced; otherwise the missing part of the path is inserted, as one
    /// member, after the last member of the deepest existing object.
    /// Returns the original bytes when the member already has that value.
    func setting(_ value: JSONCValue, at path: [String]) throws -> Data {
        guard !path.isEmpty else { throw Failure.memberMissing }
        guard case .object(var object) = root.kind else { throw Failure.notAnObject }
        var edits: [Edit] = []
        for (depth, key) in path.enumerated() {
            guard let member = object.member(key) else {
                let nested = path[(depth + 1)...].reversed().reduce(value) { .object([($1, $0)]) }
                edits = insertion(key: key, value: nested, into: object)
                break
            }
            if depth == path.count - 1 {
                if member.value.value == value { return bytes }
                edits = [replacement(of: member, with: value)]
                break
            }
            guard case .object(let child) = member.value.kind else { throw Failure.notAnObject }
            object = child
        }
        guard let expected = root.value.setting(value, at: path[...]) else { throw Failure.editFailed }
        return try applying(edits, expecting: expected)
    }

    /// Removes the member at `path` with its separating comma.
    func removing(at path: [String]) throws -> Data {
        guard let key = path.last else { throw Failure.memberMissing }
        guard case .object(let object) = node(at: Array(path.dropLast()))?.kind else {
            throw node(at: Array(path.dropLast())) == nil ? Failure.memberMissing : Failure.notAnObject
        }
        guard let index = object.members.firstIndex(where: { JSONCValue.sameScalars($0.key, key) }) else {
            throw Failure.memberMissing
        }
        guard let expected = root.value.removing(at: path[...]) else { throw Failure.editFailed }
        return try applying(removal(of: index, in: object), expecting: expected)
    }
}

extension JSONCDocument {
    struct Edit {
        let range: Range<Int>
        let text: [UInt8]
    }

    private func applying(_ edits: [Edit], expecting expected: JSONCValue) throws -> Data {
        var result = Array(bytes)
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            result.replaceSubrange(edit.range, with: edit.text)
        }
        let data = Data(result)
        do {
            guard try JSONCDocument(data, syntax: syntax).root.value == expected else { throw Failure.editFailed }
        } catch { throw Failure.editFailed }
        return data
    }

    private var characters: [UInt8] { Array(bytes) }

    // MARK: Replacement

    private func replacement(of member: Member, with value: JSONCValue) -> Edit {
        let bytes = characters
        let indent = Self.indentation(before: member.keyRange.lowerBound, in: bytes)
        let text = value.rendered(
            multiline: indent != nil, indent: indent.map { String(decoding: $0, as: UTF8.self) } ?? "",
            unit: indentUnit(in: bytes), newline: newline(in: bytes)
        )
        return Edit(range: member.value.range, text: Array(text.utf8))
    }

    // MARK: Insertion

    private func insertion(key: String, value: JSONCValue, into object: Object) -> [Edit] {
        let bytes = characters
        let unit = indentUnit(in: bytes), newline = newline(in: bytes)
        func member(indent: String, multiline: Bool) -> String {
            JSONCValue.quoted(key) + ": "
                + value.rendered(multiline: multiline, indent: indent, unit: unit, newline: newline)
        }
        guard let last = object.members.last else {
            let interior = bytes[(object.open + 1)..<object.close]
            guard interior.contains(0x0A) || interior.contains(0x0D) else {
                return [Edit(range: (object.open + 1)..<(object.open + 1),
                             text: Array(member(indent: "", multiline: false).utf8))]
            }
            let indent = String(decoding: Self.linePrefix(before: object.open, in: bytes), as: UTF8.self) + unit
            let anchor = Self.lineEndAnchor(after: object.open + 1, in: bytes)
            return [Edit(range: anchor..<anchor,
                         text: Array((newline + indent + member(indent: indent, multiline: true)).utf8))]
        }
        // A file that ends its last member with a comma keeps doing so;
        // otherwise the new member is separated by a comma after the old one.
        let end = last.comma.map { $0 + 1 } ?? last.value.range.upperBound
        let separator = last.comma == nil ? "," : ""
        let trailing = last.comma == nil ? "" : ","
        guard let indentBytes = Self.indentation(before: last.keyRange.lowerBound, in: bytes) else {
            let text = separator + " " + member(indent: "", multiline: false) + trailing
            return [Edit(range: end..<end, text: Array(text.utf8))]
        }
        let indent = String(decoding: indentBytes, as: UTF8.self)
        let anchor = Self.lineEndAnchor(after: end, in: bytes)
        let text = newline + indent + member(indent: indent, multiline: true) + trailing
        if anchor == end { return [Edit(range: end..<end, text: Array((separator + text).utf8))] }
        return [Edit(range: end..<end, text: Array(separator.utf8)),
                Edit(range: anchor..<anchor, text: Array(text.utf8))]
    }

    // MARK: Removal

    private func removal(of index: Int, in object: Object) -> [Edit] {
        let bytes = characters
        let member = object.members[index]
        var edits: [Edit] = []
        var start = member.keyRange.lowerBound
        let valueEnd = member.value.range.upperBound
        var end = member.comma.map { $0 + 1 } ?? valueEnd
        if let comma = member.comma,
           bytes[valueEnd..<comma].contains(where: { !Self.isBlank($0) && !Self.isLineBreak($0) }) {
            // A comment between the value and its comma stays: remove the
            // comma on its own, with the blanks before content that follows.
            var after = comma + 1
            while after < bytes.count, Self.isBlank(bytes[after]) { after += 1 }
            let commaEnd = after < bytes.count && !Self.isLineBreak(bytes[after]) ? after : comma + 1
            edits.append(Edit(range: comma..<commaEnd, text: []))
            end = valueEnd
        } else if member.comma == nil, index > 0, let previous = object.members[index - 1].comma {
            // The last member without its own comma takes the separator
            // before it, so the new last member has none (or keeps a
            // trailing comma when the file used one there).
            edits.append(Edit(range: previous..<(previous + 1), text: []))
        }
        if Self.indentation(before: start, in: bytes) != nil,
           let lineEnd = Self.blankLineEnd(after: end, in: bytes) {
            // The member fills its lines: remove them whole.
            start = Self.lineStart(of: start, in: bytes)
            end = lineEnd
        } else {
            // Shared with other text on a line: take the blanks on one side,
            // after it when more content follows, otherwise before it.
            var after = end
            while after < bytes.count, Self.isBlank(bytes[after]) { after += 1 }
            if after < bytes.count, !Self.isLineBreak(bytes[after]), bytes[after] != UInt8(ascii: "}") {
                end = after
            } else {
                var before = start
                while before > 0, Self.isBlank(bytes[before - 1]) { before -= 1 }
                if before > 0, !Self.isLineBreak(bytes[before - 1]) { start = before }
            }
        }
        edits.append(Edit(range: start..<end, text: []))
        return edits
    }

    // MARK: Layout

    static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    static func isLineBreak(_ byte: UInt8) -> Bool { byte == 0x0A || byte == 0x0D }

    static func lineStart(of offset: Int, in bytes: [UInt8]) -> Int {
        var start = offset
        while start > 0, !isLineBreak(bytes[start - 1]) { start -= 1 }
        return start
    }

    /// The blank prefix of the line holding `offset`, up to its first other byte.
    static func linePrefix(before offset: Int, in bytes: [UInt8]) -> ArraySlice<UInt8> {
        let start = lineStart(of: offset, in: bytes)
        var end = start
        while end < offset, isBlank(bytes[end]) { end += 1 }
        return bytes[start..<end]
    }

    /// The indentation before `offset` when only blanks precede it on its line.
    static func indentation(before offset: Int, in bytes: [UInt8]) -> ArraySlice<UInt8>? {
        let prefix = linePrefix(before: offset, in: bytes)
        return prefix.endIndex == offset ? prefix : nil
    }

    /// The offset just past the line break when only blanks follow `offset`
    /// on its line.
    static func blankLineEnd(after offset: Int, in bytes: [UInt8]) -> Int? {
        var cursor = offset
        while cursor < bytes.count, isBlank(bytes[cursor]) { cursor += 1 }
        guard cursor < bytes.count, isLineBreak(bytes[cursor]) else { return nil }
        if bytes[cursor] == 0x0D, cursor + 1 < bytes.count, bytes[cursor + 1] == 0x0A { return cursor + 2 }
        return cursor + 1
    }

    /// Where a new line goes after `offset`: before the line break that ends
    /// its line, past blanks and same-line comments that belong to the
    /// preceding text. When something else follows on the line, `offset`.
    static func lineEndAnchor(after offset: Int, in bytes: [UInt8]) -> Int {
        var cursor = offset
        while cursor < bytes.count {
            if isBlank(bytes[cursor]) {
                cursor += 1
            } else if isLineBreak(bytes[cursor]) {
                return cursor
            } else if bytes[cursor] == UInt8(ascii: "/"), cursor + 1 < bytes.count,
                      bytes[cursor + 1] == UInt8(ascii: "/") {
                while cursor < bytes.count, !isLineBreak(bytes[cursor]) { cursor += 1 }
                return cursor
            } else if bytes[cursor] == UInt8(ascii: "/"), cursor + 1 < bytes.count,
                      bytes[cursor + 1] == UInt8(ascii: "*"),
                      let close = blockCommentEnd(from: cursor, in: bytes) {
                cursor = close
            } else {
                break
            }
        }
        return offset
    }

    /// The end of a block comment that starts at `offset` and stays on one line.
    private static func blockCommentEnd(from offset: Int, in bytes: [UInt8]) -> Int? {
        var cursor = offset + 2
        while cursor + 1 < bytes.count {
            if isLineBreak(bytes[cursor]) { return nil }
            if bytes[cursor] == UInt8(ascii: "*"), bytes[cursor + 1] == UInt8(ascii: "/") { return cursor + 2 }
            cursor += 1
        }
        return nil
    }

    /// The file's line ending: that of its first line break, or LF.
    func newline(in bytes: [UInt8]) -> String {
        guard let first = bytes.firstIndex(where: Self.isLineBreak) else { return "\n" }
        if bytes[first] == 0x0A { return "\n" }
        return first + 1 < bytes.count && bytes[first + 1] == 0x0A ? "\r\n" : "\r"
    }

    /// One level of indentation: the difference between a container's
    /// elements and its closing bracket, taken from the first container laid
    /// out one element per line. Two spaces when there is none.
    func indentUnit(in bytes: [UInt8]) -> String {
        func unit(of node: Node) -> String? {
            let elements: [(start: Int, node: Node)]
            let close: Int
            switch node.kind {
            case .object(let object):
                elements = object.members.map { ($0.keyRange.lowerBound, $0.value) }
                close = object.close
            case .array(let array):
                elements = array.map { ($0.range.lowerBound, $0) }
                close = node.range.upperBound - 1
            case .scalar:
                return nil
            }
            if let first = elements.first,
               let inner = Self.indentation(before: first.start, in: bytes),
               let outer = Self.indentation(before: close, in: bytes),
               inner.count > outer.count, inner.starts(with: outer) {
                return String(decoding: inner.dropFirst(outer.count), as: UTF8.self)
            }
            for element in elements {
                if let found = unit(of: element.node) { return found }
            }
            return nil
        }
        return unit(of: root) ?? "  "
    }
}
