import JavaScriptCore
import XCTest
@testable import AskKeyDevices

/// What `site/pair.html` shows for a sync link and for a phone's (credential-sync spec → Enrollment pairing). Its own
/// scripts run here, over stand-ins for the few browser objects they use. Synthetic values only.
final class SyncEnrollmentPageTests: XCTestCase {
    private struct Shown: Equatable {
        /// The visible sections, as language and variant.
        var sections: [String]
        /// The fragment was taken out of the address.
        var isCleared: Bool
    }

    private static let mac = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Safari/605.1.15"
    private static let iPhone = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1"
    private static let weChat = iPhone + " MicroMessenger/8.0.50"

    private func page() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("site/pair.html"), encoding: .utf8)
    }

    private func matches(_ pattern: String, in text: String) throws -> [String] {
        let expression = try NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators)
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Opens the page at `fragment` in a browser that calls itself `agent`.
    private func open(_ fragment: String, agent: String, language: String) throws -> Shown {
        let html = try page(), scripts = try matches("<script>(.*?)</script>", in: html)
        XCTAssertEqual(scripts.count, 2)
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { XCTFail($1?.toString() ?? "a script failed") }
        let names = ["data-lang": try matches(#"data-lang="(\w+)""#, in: html), "data-variant": try matches(#"data-variant="(\w+)""#, in: html)]
        context.setObject(names, forKeyedSubscript: "names" as NSString)
        context.setObject(["hash": fragment, "pathname": "/pair"], forKeyedSubscript: "location" as NSString)
        context.setObject(["userAgent": agent, "language": language], forKeyedSubscript: "navigator" as NSString)
        context.evaluateScript("""
            var cleared = null, elements = {};
            for (const kind in names) elements[kind] = names[kind].map(name => ({ hidden: false, getAttribute: () => name }));
            var history = { replaceState: (state, title, address) => { cleared = address; location.hash = ""; } };
            var document = { documentElement: {}, querySelectorAll: query => elements[query.slice(1, -1)] };
            """)
        context.evaluateScript(scripts[0])
        // What the second script can still find of the link is the length alone.
        let kept = context.evaluateScript("Object.values(globalThis).filter(value => typeof value === 'string').join()")?.toString() ?? ""
        XCTAssertFalse(fragment.count > 1 && kept.contains(String(fragment.dropFirst())))
        context.evaluateScript(scripts[1])
        let shown = context.evaluateScript("""
            elements["data-lang"].filter(block => !block.hidden).map(block => block.getAttribute()).concat(
                Array.from(new Set(elements["data-variant"].filter(section => !section.hidden).map(section => section.getAttribute()))))
            """)?.toArray() as? [String]
        return Shown(sections: try XCTUnwrap(shown), isCleared: context.evaluateScript("cleared")?.toString() == "/pair")
    }

    func testASyncLinkIsForTheMacToAddOnEveryDevice() throws {
        let link = try SyncEnrollmentVectorTests.tableLink(), pairing = link.pairing
        func fragment(_ text: String) -> String { "#" + text.dropFirst(PairingQRPayload.prefix.count) }
        XCTAssertEqual(link.text.count, SyncEnrollmentLink.textLength)
        XCTAssertTrue(PairingQRPayload.prefix.hasSuffix("/pair#"))

        let devices = [(Self.mac, "other"), (Self.iPhone, "iphone"), (Self.weChat, "wechat")]
        for (agent, otherwise) in devices {
            for (language, block) in [("en-US", "en"), ("zh-CN", "zh")] {
                XCTAssertEqual(try open(fragment(link.text), agent: agent, language: language), Shown(sections: [block, "sync"], isCleared: true))
                XCTAssertEqual(try open(fragment(pairing.text), agent: agent, language: language),
                               Shown(sections: [block, otherwise], isCleared: true))
                for near in [fragment(link.text + "A"), String(fragment(link.text).dropLast())] {
                    XCTAssertEqual(try open(near, agent: agent, language: language), Shown(sections: [block, otherwise], isCleared: true))
                }
                XCTAssertEqual(try open("", agent: agent, language: language), Shown(sections: [block, otherwise], isCleared: false))
            }
        }
        let texts = try matches(#"<section data-variant="sync" hidden>\s*<h1>(.*?)</h1>\s*</section>"#, in: page())
        XCTAssertEqual(texts.first, "This link adds a Mac. Paste it into Ask Key on that Mac.")
        XCTAssertEqual(texts.count, 2, "in both languages")
    }
}
