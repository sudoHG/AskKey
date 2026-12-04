import XCTest
@testable import AskKeyBroker

/// A caller's self-declared name and purpose pass one check for read, write
/// and organize requests, at the Broker boundary and in the approval queue.
final class BrokerDeclarationTests: XCTestCase {
    private static let rejected: [(String, String)] = [
        ("line separator", "Codex\u{2028}wants to use staging-db"),
        ("paragraph separator", "Codex\u{2029}staging-db"),
        ("many line separators", "Codex" + String(repeating: "\u{2028}", count: 1_000) + "Codex"),
        ("line feed", "Codex\nstaging-db"),
        ("carriage return", "Codex\rstaging-db"),
        ("next line", "Codex\u{0085}staging-db"),
        ("right-to-left override", "Codex\u{202E}bd-gnigats"),
        ("right-to-left isolate", "Codex\u{2067}staging-db\u{2069}"),
        ("zero-width joiner", "Co\u{200D}dex"),
        ("over-long", String(repeating: "x", count: BrokerLimits.maximumFieldBytes + 1)),
    ]

    func testSharedCheckRejectsControlFormatAndLineBreakCharacters() {
        for (label, text) in Self.rejected {
            XCTAssertFalse(BrokerDeclaration.isValid(text), label)
        }
        for valid in [nil, "", "   ", "Codex", "  Claude Code  ", "Café Agent — naïve “quoted”", "deploy the nightly build",
                      String(repeating: "x", count: BrokerLimits.maximumFieldBytes)] {
            XCTAssertTrue(BrokerDeclaration.isValid(valid), String(describing: valid))
        }
        XCTAssertEqual(BrokerDeclaration.sanitized("  Codex \n"), "Codex")
        XCTAssertNil(BrokerDeclaration.sanitized(" \n "))
    }

    func testReadWriteAndOrganizeRequestsShareTheCheck() {
        for (label, text) in Self.rejected {
            for (name, purpose) in [(text, nil), (nil, text)] as [(String?, String?)] {
                XCTAssertFalse(BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: ["TOKEN"],
                    callerName: name, callerPurpose: purpose).declarationsAreValid, "read: \(label)")
                for action in Self.actions {
                    let write = AgentTextWriteRequest(operationID: "op", action: action, callerName: name, callerPurpose: purpose)
                    XCTAssertFalse(write.declarationsAreValid, "\(action.operation): \(label)")
                    XCTAssertFalse(write.isBounded, "\(action.operation): \(label)")
                }
            }
        }
        for action in Self.actions {
            let write = AgentTextWriteRequest(operationID: "op", action: action, callerName: " Codex ",
                callerPurpose: "Rotate the synthetic token")
            XCTAssertTrue(write.isBounded, "\(action.operation)")
        }
    }

    func testUsageInstructionsKeepLineFeedsAndTabsButNoInvisibleCharacters() {
        let component = BrokerCredentialComponentInput(name: "TOKEN", value: .text("synthetic"), delivery: .none)
        func requests(_ instructions: String) -> [AgentTextWriteRequest] {
            [AgentTextWriteRequest(operationID: "op", action: .createBundle(name: "Synthetic", components: [component],
                                                                            usageInstructions: instructions)),
             AgentTextWriteRequest(operationID: "op", action: .modifyBundle(name: "Synthetic", usageInstructions: instructions))]
        }
        let rejected: [(String, String)] = [
            ("tag characters", "Use for staging.\u{E0020}\u{E0049}\u{E0067}\u{E006E}"),
            ("right-to-left override", "Use for \u{202E}gnigats"),
            ("first strong isolate", "Use for \u{2068}staging\u{2069}"),
            ("zero-width space format", "Use\u{200B}\u{2060}for staging"),
            ("line separator", "Use for staging\u{2028}and production"),
            ("paragraph separator", "Use for staging\u{2029}and production"),
            ("variation selector", "Use for staging\u{FE00}\u{FE01}\u{FE0D}"),
            ("supplementary variation selectors", "Use for staging\u{E0100}\u{E01EF}"),
            ("combining grapheme joiner", "Use for\u{034F} staging"),
            ("Hangul fillers", "Use for \u{115F}\u{1160}\u{3164}\u{FFA0} staging"),
            ("Mongolian free variation selector", "Use for \u{180B}staging"),
            ("Khmer inherent vowels", "Use for \u{17B4}\u{17B5}staging"),
        ]
        for (label, text) in rejected {
            for request in requests(text) { XCTAssertFalse(request.isBounded, "\(request.action.operation): \(label)") }
        }
        for text in ["Use for staging only.\n\n\tKeep values out of logs.\nCafé, naïve, “quoted”.",
                     "\u{26A0}\u{FE0F} Keep values out of logs.", "Text style \u{2139}\u{FE0E} only."] {
            for request in requests(text) { XCTAssertTrue(request.isBounded, "\(request.action.operation): \(text)") }
        }
    }

    func testApprovalQueueRejectsInvalidDeclarations() throws {
        let machine = BrokerApprovalStateMachine()
        for (index, (label, text)) in Self.rejected.enumerated() {
            for (name, purpose) in [(text, nil), (nil, text)] as [(String?, String?)] {
                XCTAssertThrowsError(try machine.submit(Self.approval("rejected-\(index)", name: name, purpose: purpose)), label) {
                    XCTAssertEqual($0 as? BrokerApprovalError, .invalidRequest)
                }
            }
        }
        XCTAssertEqual(try machine.submit(Self.approval("accepted", name: "Codex", purpose: "deploy")).state, .pending)
    }

    func testBoundRequestStateNeedsNoCallerTicket() throws {
        let machine = BrokerApprovalStateMachine(authenticate: { _ in true })
        let request = Self.approval("bound", name: "Codex", purpose: nil)
        XCTAssertNil(machine.state(of: request))
        let ticket = try machine.submit(request)
        XCTAssertEqual(machine.state(of: request), .pending)
        let other = Self.approval("bound", name: "Codex", purpose: nil, digest: String(repeating: "b", count: 64))
        XCTAssertNil(machine.state(of: other), "another payload under the same operation is not bound")
        _ = try machine.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .deny)
        XCTAssertEqual(machine.state(of: request), .denied)
    }

    private static let actions: [AgentTextWriteAction] = [
        .create(name: "Synthetic", value: "synthetic-value"),
        .modifyBundle(name: "Synthetic", changes: [.remove("TOKEN")], usageInstructions: nil, group: nil),
        .delete(name: "Synthetic"),
        .organize([.createGroup("Synthetic Group")]),
    ]

    private static func approval(_ operationID: String, name: String?, purpose: String?,
                                 digest: String = String(repeating: "a", count: 64)) -> BrokerApprovalOperationRequest {
        .init(operationID: operationID, credentialID: "synthetic-credential", targetID: "synthetic-credential",
              operation: .modify, payloadDigest: digest, credentialName: "Synthetic", callerName: name, callerPurpose: purpose)
    }
}
