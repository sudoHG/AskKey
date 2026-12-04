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
