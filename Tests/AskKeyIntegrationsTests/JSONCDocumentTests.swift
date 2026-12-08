import Foundation
import XCTest
@testable import AskKeyIntegrations

final class JSONCDocumentTests: XCTestCase {
    func testStrictJSONDecodesEveryValueKindAndMapsMemberRanges() throws {
        let text = #"{"a": 1, "b": [true, false, null], "c": {"d": "x", "e": -1.5e3}}"#
        let document = try JSONCDocument(Data(text.utf8), syntax: .json)
        XCTAssertEqual(document.value(at: ["a"]), .integer(1))
        XCTAssertEqual(document.value(at: ["b"]), .array([.bool(true), .bool(false), .null]))
        XCTAssertEqual(document.value(at: ["c", "d"]), .string("x"))
        XCTAssertEqual(document.value(at: ["c", "e"]), .number("-1.5e3"))
        XCTAssertNil(document.value(at: ["c", "missing"]))
        XCTAssertNil(document.value(at: ["a", "not-an-object"]))
        guard case .object(let root) = document.root.kind, let member = root.member("c") else {
            return XCTFail("root must be an object with c")
        }
        let bytes = Array(text.utf8)
        XCTAssertEqual(String(decoding: bytes[member.keyRange], as: UTF8.self), #""c""#)
        XCTAssertEqual(String(decoding: bytes[member.value.range], as: UTF8.self), #"{"d": "x", "e": -1.5e3}"#)
        XCTAssertNil(member.comma)
        XCTAssertEqual(root.members.map(\.key), ["a", "b", "c"])
        XCTAssertEqual(root.open, 0)
        XCTAssertEqual(root.close, bytes.count - 1)
    }

    func testJSONCAcceptsCommentsInEveryPositionAndTrailingCommas() throws {
        let text = """
        // leading line comment
        /* leading block */ { // after open
          /* before key */ "a" /* before colon */ : /* before value */ 1 /* before comma */ , // after comma
          "list": [ /* in array */ 1, // element
            2, /* trailing element comma */ ],
          "nested": { "k": "v", }, /* trailing member comma */
        } // after root
        /* trailing block */
        """
        let document = try JSONCDocument(Data(text.utf8), syntax: .jsonc)
        XCTAssertEqual(document.value(at: []), .object([
            ("a", .integer(1)), ("list", .array([.integer(1), .integer(2)])),
            ("nested", .object([("k", .string("v"))])),
        ]))
        XCTAssertThrowsError(try JSONCDocument(Data(text.utf8), syntax: .json)) {
            XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid)
        }
    }

    func testStrictJSONRejectsEachJSONCExtension() throws {
        for text in [#"{"a": 1,}"#, "[1,]", #"{"a": 1} // c"#, #"/* c */ {"a": 1}"#, "{\"a\": // c\n1}"] {
            XCTAssertNoThrow(try JSONCDocument(Data(text.utf8), syntax: .jsonc), text)
            XCTAssertThrowsError(try JSONCDocument(Data(text.utf8), syntax: .json), text) {
                XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid, text)
            }
        }
    }

    func testDuplicateKeysAreRejectedInBothSyntaxesAtAnyDepth() {
        // Escaped spellings of one key, and canonically equivalent keys, are duplicates too.
        for text in [#"{"a": 1, "a": 2}"#, #"{"x": {"k": 1, "k": 1}}"#, #"[{"k": 1, "k": 2}]"#,
                     #"{"a": 1, "\u0061": 2}"#, "{\"\u{E9}\": 1, \"e\u{301}\": 2}"] {
            for syntax in [JSONCDocument.Syntax.json, .jsonc] {
                XCTAssertThrowsError(try JSONCDocument(Data(text.utf8), syntax: syntax), text) {
                    XCTAssertEqual($0 as? JSONCDocument.Failure, .duplicateKey, text)
                }
            }
        }
    }

    func testStringsKeepCommentMarkersBracesEscapedQuotesAndUnicodeEscapes() throws {
        let text = #"""
        {"url": "https://example.invalid//path", "glob": "/* not a comment */ // nor this",
         "braces": "{}[],:", "quote": "say \"hi\" \\ \/", "escapes": "\b\f\n\r\t",
         "unicode": "café 😀 \u0000", "pair": "\ud83d\ude00", "raw": "Ünïcödé ✓"}
        """#
        for syntax in [JSONCDocument.Syntax.json, .jsonc] {
            let document = try JSONCDocument(Data(text.utf8), syntax: syntax)
            XCTAssertEqual(document.value(at: ["url"]), .string("https://example.invalid//path"))
            XCTAssertEqual(document.value(at: ["glob"]), .string("/* not a comment */ // nor this"))
            XCTAssertEqual(document.value(at: ["braces"]), .string("{}[],:"))
            XCTAssertEqual(document.value(at: ["quote"]), .string(#"say "hi" \ /"#))
            XCTAssertEqual(document.value(at: ["escapes"]), .string("\u{08}\u{0C}\n\r\t"))
            XCTAssertEqual(document.value(at: ["unicode"]), .string("caf\u{E9} \u{1F600} \u{0}"))
            XCTAssertEqual(document.value(at: ["pair"]), .string("\u{1F600}"))
            XCTAssertEqual(document.value(at: ["raw"]), .string("\u{DC}n\u{EF}c\u{F6}d\u{E9} \u{2713}"))
        }
    }

    func testMalformedDocumentsAreRejected() {
        let invalid = ["", "   ", "{", "}", #"{"a"}"#, #"{"a":}"#, "{,}", "[,]", "[1 2]", #"{"a": 1 "b": 2}"#,
                       "01", "1.", ".5", "-", "1e", "+1", "tru", "nul", "True", #""unterminated"#,
                       #""bad \x escape""#, #""\ud800""#, #""\udc00""#, #""\ud800A""#, #""\u12G4""#,
                       "\"tab\there\"", "{} {}", #"{"a": 1}}"#, "{'a': 1}", #"{a: 1}"#, "NaN", "[1,,2]"]
        for text in invalid {
            for syntax in [JSONCDocument.Syntax.json, .jsonc] {
                XCTAssertThrowsError(try JSONCDocument(Data(text.utf8), syntax: syntax), text) {
                    XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid, text)
                }
            }
        }
        for text in ["// only a comment", "/* unterminated", #"{"a": 1 /* open }"#, "{} /", "{/}"] {
            XCTAssertThrowsError(try JSONCDocument(Data(text.utf8), syntax: .jsonc), text) {
                XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid, text)
            }
        }
        for bytes in [[0x22, 0xFF, 0x22], [0x7B, 0x7D, 0x20, 0x2F, 0x2F, 0xC3]] as [[UInt8]] {
            XCTAssertThrowsError(try JSONCDocument(Data(bytes), syntax: .jsonc)) {
                XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid)
            }
        }
    }

    func testNestingDepthIsBounded() throws {
        let limit = JSONCDocument.maximumDepth
        let deepest = String(repeating: "[", count: limit) + String(repeating: "]", count: limit)
        XCTAssertNoThrow(try JSONCDocument(Data(deepest.utf8), syntax: .json))
        let tooDeep = "[" + deepest + "]"
        XCTAssertThrowsError(try JSONCDocument(Data(tooDeep.utf8), syntax: .json)) {
            XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid)
        }
        let objects = String(repeating: #"{"k":"#, count: limit + 1) + "1" + String(repeating: "}", count: limit + 1)
        XCTAssertThrowsError(try JSONCDocument(Data(objects.utf8), syntax: .jsonc)) {
            XCTAssertEqual($0 as? JSONCDocument.Failure, .invalid)
        }
    }

    func testByteOrderMarkIsAcceptedAndKeptByEdits() throws {
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"a": 1}"#.utf8)
        let document = try JSONCDocument(bytes, syntax: .json)
        XCTAssertEqual(document.value(at: ["a"]), .integer(1))
        let edited = try document.setting(.bool(true), at: ["askkey"])
        XCTAssertEqual(edited, Data([0xEF, 0xBB, 0xBF]) + Data(#"{"a": 1, "askkey": true}"#.utf8))
        XCTAssertEqual(try JSONCDocument(edited, syntax: .json).removing(at: ["askkey"]), bytes)
    }

    func testValueEqualityIgnoresMemberOrderButComparesScalarsExactly() {
        XCTAssertEqual(JSONCValue.object([("a", .integer(1)), ("b", .null)]),
                       .object([("b", .null), ("a", .integer(1))]))
        XCTAssertNotEqual(JSONCValue.object([("a", .integer(1))]), .object([("a", .integer(1)), ("b", .null)]))
        XCTAssertEqual(JSONCValue.number("1"), .number("1.0"))
        XCTAssertEqual(JSONCValue.number("1e1"), .number("10"))
        XCTAssertNotEqual(JSONCValue.number("1"), .string("1"))
        XCTAssertNotEqual(JSONCValue.array([.integer(1), .integer(2)]), .array([.integer(2), .integer(1)]))
        // Canonically equivalent strings are still different configuration text.
        XCTAssertNotEqual(JSONCValue.string("\u{E9}"), .string("e\u{301}"))
        XCTAssertNotEqual(JSONCValue.string("Ask Key"), .string("Ask \u{212A}ey"))
        XCTAssertNil(JSONCValue.object([("Ask Key", .null)])["Ask \u{212A}ey"])
    }
}
