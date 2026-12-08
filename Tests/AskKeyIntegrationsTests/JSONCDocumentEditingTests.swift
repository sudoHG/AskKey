import Foundation
import XCTest
@testable import AskKeyIntegrations

final class JSONCDocumentEditingTests: XCTestCase {
    private let entry = JSONCValue.object([("command", .string("x")), ("args", .array([.string("mcp")]))])

    func testInsertAfterLastMemberFollowsIndentationAndLineEndings() throws {
        for newline in ["\n", "\r\n"] {
            let original = lines(["{", #"  "a": 1,"#, #"  "b": "two""#, "}", ""], newline)
            let result = try set(original, ["askkey"], entry, syntax: .json)
            XCTAssertEqual(result, lines([
                "{", #"  "a": 1,"#, #"  "b": "two","#, #"  "askkey": {"#, #"    "command": "x","#,
                #"    "args": ["#, #"      "mcp""#, "    ]", "  }", "}", "",
            ], newline))
            assertSingleInsertion(original, result, inserted: "," + lines([
                "", #"  "askkey": {"#, #"    "command": "x","#, #"    "args": ["#, #"      "mcp""#, "    ]", "  }",
            ], newline))
        }
    }

    func testInsertCreatesMissingParentsAsOneMemberOfTheDeepestObject() throws {
        let original = "{\n  \"theme\": \"dark\"\n}\n"
        let value = JSONCValue.object([("type", .string("local")), ("command", .array([.string("x"), .string("mcp")]))])
        let result = try set(original, ["mcp", "servers", "askkey"], value)
        XCTAssertEqual(result, lines([
            "{", #"  "theme": "dark","#, #"  "mcp": {"#, #"    "servers": {"#, #"      "askkey": {"#,
            #"        "type": "local","#, #"        "command": ["#, #"          "x","#, #"          "mcp""#,
            "        ]", "      }", "    }", "  }", "}", "",
        ]))

        let nested = "{\n  \"mcpServers\": {\n    \"other\": {\"command\": \"o\"}\n  }\n}\n"
        XCTAssertEqual(try set(nested, ["mcpServers", "askkey"], .object([("command", .string("x"))])), lines([
            "{", #"  "mcpServers": {"#, #"    "other": {"command": "o"},"#, #"    "askkey": {"#,
            #"      "command": "x""#, "    }", "  }", "}", "",
        ]))
    }

    func testInsertIntoEmptyObjects() throws {
        let value = JSONCValue.object([("command", .string("x"))])
        XCTAssertEqual(try set("{}", ["askkey"], value, syntax: .json), #"{"askkey": {"command": "x"}}"#)
        XCTAssertEqual(try set("{}\n", ["askkey"], value, syntax: .json), "{\"askkey\": {\"command\": \"x\"}}\n")
        XCTAssertEqual(try set("{\n}\n", ["askkey"], value, syntax: .json),
                       lines(["{", #"  "askkey": {"#, #"    "command": "x""#, "  }", "}", ""]))
        XCTAssertEqual(try set("{\r\n}", ["askkey"], .bool(true)), "{\r\n  \"askkey\": true\r\n}")
        XCTAssertEqual(try set("{ // empty\n}", ["askkey"], .bool(true)), "{ // empty\n  \"askkey\": true\n}")
        XCTAssertEqual(try set(#"{"mcpServers": {}}"#, ["mcpServers", "askkey"], .bool(true)),
                       #"{"mcpServers": {"askkey": true}}"#)
        let fourSpaces = lines(["{", #"    "keep": 1,"#, #"    "mcpServers": {"#, "    }", "}"])
        XCTAssertEqual(try set(fourSpaces, ["mcpServers", "askkey"], .bool(true), syntax: .json), lines([
            "{", #"    "keep": 1,"#, #"    "mcpServers": {"#, #"        "askkey": true"#, "    }", "}",
        ]))
    }

    func testInsertKeepsTrailingCommaStyleAndSameLineComments() throws {
        XCTAssertEqual(try set("{\n  \"a\": 1,\n}", ["askkey"], .bool(true)), "{\n  \"a\": 1,\n  \"askkey\": true,\n}")
        XCTAssertEqual(try set("{\n  \"a\": 1 // keep\n}", ["askkey"], .bool(true)),
                       "{\n  \"a\": 1, // keep\n  \"askkey\": true\n}")
        XCTAssertEqual(try set("{\n  \"a\": 1 /* keep */\n}", ["askkey"], .bool(true)),
                       "{\n  \"a\": 1, /* keep */\n  \"askkey\": true\n}")
        XCTAssertEqual(try set("{\n  \"a\": 1, // keep\n}", ["askkey"], .bool(true)),
                       "{\n  \"a\": 1, // keep\n  \"askkey\": true,\n}")
        XCTAssertEqual(try set("{\n  \"a\": 1 }", ["askkey"], .bool(true)), "{\n  \"a\": 1,\n  \"askkey\": true }")
    }

    func testInsertInlineAndTabIndentedObjects() throws {
        let value = JSONCValue.object([("command", .string("x"))])
        XCTAssertEqual(try set(#"{"a": 1, "b": 2}"#, ["askkey"], value, syntax: .json),
                       #"{"a": 1, "b": 2, "askkey": {"command": "x"}}"#)
        XCTAssertEqual(try set(#"{"a": 1,}"#, ["askkey"], .null), #"{"a": 1, "askkey": null,}"#)
        XCTAssertEqual(try set("{\n\t\"a\": 1\n}", ["askkey"], value, syntax: .json),
                       "{\n\t\"a\": 1,\n\t\"askkey\": {\n\t\t\"command\": \"x\"\n\t}\n}")
    }

    func testInsertedKeysAndStringsAreEscaped() throws {
        let result = try set("{}", ["a\"b\\c"], .string("line\nbreak\u{1}\t"), syntax: .json)
        XCTAssertEqual(result, #"{"a\"b\\c": "line\nbreak\u0001\t"}"#)
        XCTAssertEqual(try JSONCDocument(Data(result.utf8), syntax: .json).value(at: ["a\"b\\c"]),
                       .string("line\nbreak\u{1}\t"))
    }

    func testReplaceChangesOnlyTheMemberValue() throws {
        let original = "{\n  \"askkey\": {\"command\": \"old\"}, // owned\n  \"z\": 0\n}\n"
        let result = try set(original, ["askkey"], .object([("command", .string("new"))]))
        XCTAssertEqual(result, "{\n  \"askkey\": {\n    \"command\": \"new\"\n  }, // owned\n  \"z\": 0\n}\n")
        XCTAssertEqual(try set(#"{"a": 1, "askkey": false}"#, ["askkey"], .bool(true), syntax: .json),
                       #"{"a": 1, "askkey": true}"#)
        let same = #"{"askkey": {"args": ["mcp"], "command": "x"} }"#
        XCTAssertEqual(try set(same, ["askkey"], entry, syntax: .json), same, "An equal value leaves the bytes alone")
    }

    func testRemoveFirstMiddleLastAndOnlyMember() throws {
        for newline in ["\n", "\r\n"] {
            let first = lines(["{", #"  "askkey": {"#, #"    "command": "x""#, "  },", #"  "b": 2"#, "}", ""], newline)
            XCTAssertEqual(try remove(first, ["askkey"]), lines(["{", #"  "b": 2"#, "}", ""], newline))
            let middle = lines(["{", #"  "a": 1,"#, #"  "askkey": 2,"#, #"  "b": 3"#, "}"], newline)
            XCTAssertEqual(try remove(middle, ["askkey"]), lines(["{", #"  "a": 1,"#, #"  "b": 3"#, "}"], newline))
            let last = lines(["{", #"  "a": 1, // about a"#, #"  "askkey": 2"#, "}"], newline)
            XCTAssertEqual(try remove(last, ["askkey"]), lines(["{", #"  "a": 1 // about a"#, "}"], newline))
            let only = lines(["{", #"  "askkey": 2"#, "}"], newline)
            XCTAssertEqual(try remove(only, ["askkey"]), lines(["{", "}"], newline))
            let trailing = lines(["{", #"  "a": 1,"#, #"  "askkey": 2,"#, "}"], newline)
            XCTAssertEqual(try remove(trailing, ["askkey"]), lines(["{", #"  "a": 1,"#, "}"], newline))
            let onlyTrailing = lines(["{", #"  "askkey": 2,"#, "}"], newline)
            XCTAssertEqual(try remove(onlyTrailing, ["askkey"]), lines(["{", "}"], newline))
        }
    }

    func testRemoveInlineMembers() throws {
        XCTAssertEqual(try remove(#"{"askkey": 1, "a": 2}"#, ["askkey"]), #"{"a": 2}"#)
        XCTAssertEqual(try remove(#"{"a": 1, "askkey": 2, "b": 3}"#, ["askkey"]), #"{"a": 1, "b": 3}"#)
        XCTAssertEqual(try remove(#"{"a": 1, "askkey": 2}"#, ["askkey"]), #"{"a": 1}"#)
        XCTAssertEqual(try remove(#"{"askkey": 2}"#, ["askkey"]), "{}")
        XCTAssertEqual(try remove(#"{"a": 1, "askkey": 2,}"#, ["askkey"]), #"{"a": 1,}"#)
        XCTAssertEqual(try remove("{\n  \"askkey\": 2, \"a\": 1\n}", ["askkey"]), "{\n  \"a\": 1\n}")
    }

    func testRemoveKeepsCommentsAroundTheMember() throws {
        let original = lines(["{", "  // servers", #"  "a": 1,"#, "  /* Ask Key */", #"  "askkey": 2"#, "}"])
        XCTAssertEqual(try remove(original, ["askkey"]),
                       lines(["{", "  // servers", #"  "a": 1"#, "  /* Ask Key */", "}"]))
        let trailingComment = lines(["{", #"  "askkey": 2, // owned"#, #"  "a": 1"#, "}"])
        XCTAssertEqual(try remove(trailingComment, ["askkey"]), lines(["{", "  // owned", #"  "a": 1"#, "}"]))
        // A comment between the value and its comma survives the removal.
        let beforeComma = lines(["{", #"  "askkey": 1 /* keep */,"#, #"  "b": 2"#, "}"])
        XCTAssertEqual(try remove(beforeComma, ["askkey"]), lines(["{", "  /* keep */", #"  "b": 2"#, "}"]))
        let leadingComma = lines(["{", #"  "askkey": 1"#, "  // staging server", #"  , "b": 2"#, "}"])
        XCTAssertEqual(try remove(leadingComma, ["askkey"]), lines(["{", "  // staging server", #"  "b": 2"#, "}"]))
    }

    func testRemoveNestedMember() throws {
        let original = lines([
            "{", #"  "mcpServers": {"#, #"    "askkey": {"command": "x"},"#, #"    "other": {}"#, "  },", #"  "z": 1"#, "}",
        ])
        XCTAssertEqual(try remove(original, ["mcpServers", "askkey"], syntax: .json),
                       lines(["{", #"  "mcpServers": {"#, #"    "other": {}"#, "  },", #"  "z": 1"#, "}"]))
    }

    func testInsertThenRemoveRestoresEveryLayoutByteForByte() throws {
        let layouts = [
            "{\n  \"a\": 1,\n  \"b\": \"two\"\n}\n", "{\r\n  \"a\": 1\r\n}\r\n", "{\n\t\"a\": 1\n}", "{}", "{}\n",
            "{\n}\n", "{\n  \"a\": 1,\n}", "{\n  \"a\": 1 // keep\n}", #"{"a": 1, "b": 2}"#, #"{"a": 1,}"#,
            "{ // empty\n}", "{\n  \"a\": [\n    1,\n    2\n  ] /* list */\n}\n",
        ]
        for original in layouts {
            let document = try JSONCDocument(Data(original.utf8), syntax: .jsonc)
            let inserted = try document.setting(entry, at: ["askkey"])
            let removed = try JSONCDocument(inserted, syntax: .jsonc).removing(at: ["askkey"])
            XCTAssertEqual(String(decoding: removed, as: UTF8.self), original, original)
        }
    }

    func testCommentedCRLFDocumentKeepsEveryByteOutsideTheNewMember() throws {
        let original = lines([
            "// OpenCode configuration",
            "{",
            #"  "$schema": "https://example.invalid/config.json", // schema"#,
            "  /* providers */",
            #"  "provider": {"#,
            #"    "synthetic": { "options": { "baseURL": "http://example.invalid/v1//x" } },"#,
            "  },",
            #"  "note": "has /* and */ and // and {braces} and \"quotes\" and é","#,
            #"  "mcp": {"#,
            #"    "other": { "type": "local", "command": ["other"], }, // keep"#,
            "  },",
            "}",
            "",
        ], "\r\n")
        let value = JSONCValue.object([("type", .string("local")), ("command", .array([.string("x"), .string("mcp")]))])
        let result = try set(original, ["mcp", "servers", "askkey"], value)
        let inserted = lines([
            "", #"    "servers": {"#, #"      "askkey": {"#, #"        "type": "local","#, #"        "command": ["#,
            #"          "x","#, #"          "mcp""#, "        ]", "      }", "    },",
        ], "\r\n")
        assertSingleInsertion(original, result, inserted: inserted)
        let document = try JSONCDocument(Data(result.utf8), syntax: .jsonc)
        XCTAssertEqual(document.value(at: ["mcp", "servers", "askkey"]), value)
        XCTAssertEqual(document.value(at: ["note"]),
                       .string("has /* and */ and // and {braces} and \"quotes\" and \u{E9}"))
        XCTAssertEqual(String(decoding: try document.removing(at: ["mcp", "servers"]), as: UTF8.self), original)
    }

    func testEditsRejectNonObjectsAndMissingMembers() {
        func failure(_ body: () throws -> Data) -> JSONCDocument.Failure? {
            do { _ = try body(); return nil } catch { return error as? JSONCDocument.Failure }
        }
        func document(_ text: String) throws -> JSONCDocument { try JSONCDocument(Data(text.utf8), syntax: .jsonc) }
        XCTAssertEqual(failure { try document(#"{"mcp": []}"#).setting(.null, at: ["mcp", "servers"]) }, .notAnObject)
        XCTAssertEqual(failure { try document("[]").setting(.null, at: ["a"]) }, .notAnObject)
        XCTAssertEqual(failure { try document("{}").setting(.null, at: []) }, .memberMissing)
        XCTAssertEqual(failure { try document("{}").removing(at: ["missing"]) }, .memberMissing)
        XCTAssertEqual(failure { try document("{}").removing(at: ["x", "y"]) }, .memberMissing)
        XCTAssertEqual(failure { try document(#"{"mcp": 1}"#).removing(at: ["mcp", "servers"]) }, .notAnObject)
        XCTAssertEqual(failure { try document("{}").removing(at: []) }, .memberMissing)
        XCTAssertEqual(failure { try document("{}").setting(.number("01"), at: ["a"]) }, .editFailed)
        let decomposed = "{\"e\u{301}\": 1}"
        XCTAssertEqual(failure { try document(decomposed).setting(.null, at: ["\u{E9}"]) }, .editFailed,
                       "A key another reader may treat as a duplicate is never written")
    }

    // MARK: Helpers

    private func lines(_ lines: [String], _ newline: String = "\n") -> String {
        lines.joined(separator: newline)
    }

    private func set(_ text: String, _ path: [String], _ value: JSONCValue,
                     syntax: JSONCDocument.Syntax = .jsonc) throws -> String {
        let result = try JSONCDocument(Data(text.utf8), syntax: syntax).setting(value, at: path)
        XCTAssertEqual(try JSONCDocument(result, syntax: syntax).value(at: path), value)
        return String(decoding: result, as: UTF8.self)
    }

    private func remove(_ text: String, _ path: [String], syntax: JSONCDocument.Syntax = .jsonc) throws -> String {
        let result = try JSONCDocument(Data(text.utf8), syntax: syntax).removing(at: path)
        XCTAssertNil(try JSONCDocument(result, syntax: syntax).value(at: path))
        return String(decoding: result, as: UTF8.self)
    }

    /// The result is the original with `inserted` at one offset: every byte
    /// before and after it is unchanged.
    private func assertSingleInsertion(_ original: String, _ result: String, inserted: String,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let before = Array(original.utf8), after = Array(result.utf8), text = Array(inserted.utf8)
        guard after.count == before.count + text.count else {
            return XCTFail("Unexpected length change", file: file, line: line)
        }
        let found = (0...before.count).contains { offset in
            after[..<offset].elementsEqual(before[..<offset])
                && after[offset..<(offset + text.count)].elementsEqual(text)
                && after[(offset + text.count)...].elementsEqual(before[offset...])
        }
        XCTAssertTrue(found, "Bytes outside the inserted member changed", file: file, line: line)
    }
}
