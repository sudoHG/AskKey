import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// A frozen write lives exactly as long as the request it is bound to: a
/// commit with someone else's ticket never discards what the card shows.
final class AgentWriteFrozenLifecycleTests: AgentTextWriteTestSupport {
    func testMismatchedCommitKeepsTheFrozenWriteAndItsSummary() throws {
        let harness = try makeHarness { _ in true }
        let created = try harness.vault.createBundleCredential(.init(name: "Synthetic", components: [
            .init(name: "TOKEN", value: .text("synthetic-old"), delivery: .environmentVariable("SYNTHETIC_TOKEN")),
        ]), using: .allow)
        let request = AgentTextWriteRequest(operationID: "mismatched-commit", action: .modifyBundle(name: created.name,
            changes: [.upsert(.init(name: "TOKEN", value: .text("synthetic-new"), delivery: .environmentVariable("SYNTHETIC_TOKEN")))],
            usageInstructions: "Rotated by a synthetic test"))
        let ticket = try submitted(harness.vault.requestAgentTextWrite(request))
        let shown = try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
            requestID: ticket.requestID, capability: ticket.capability)

        for (requestID, capability) in [(UUID().uuidString, UUID().uuidString), (ticket.requestID, UUID().uuidString)] {
            XCTAssertThrowsError(try harness.vault.commitAgentTextWrite(request, requestID: requestID, capability: capability)) {
                XCTAssertEqual($0 as? BrokerApprovalError, .requestNotFound)
            }
            XCTAssertEqual(try harness.vault.approvalRequests.status(requestID: ticket.requestID, capability: ticket.capability),
                           .pending)
            XCTAssertEqual(try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
                requestID: ticket.requestID, capability: ticket.capability), shown, "the card keeps its summary")
        }
        // Freezing the same request again returns the same ticket and the same content.
        let again = try submitted(harness.vault.requestAgentTextWrite(request))
        XCTAssertEqual(again.requestID, ticket.requestID)
        XCTAssertEqual(try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
            requestID: ticket.requestID, capability: ticket.capability), shown)

        _ = try harness.vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .once)
        XCTAssertThrowsError(try harness.vault.commitAgentTextWrite(request, requestID: UUID().uuidString,
                                                                     capability: UUID().uuidString))
        XCTAssertEqual(try harness.vault.commitAgentTextWrite(request, requestID: ticket.requestID,
                                                              capability: ticket.capability).credentialID, created.id)
        XCTAssertThrowsError(try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
            requestID: ticket.requestID, capability: ticket.capability), "a committed write is released")
    }

    func testTheBoundRequestEndingReleasesTheFrozenWrite() throws {
        let harness = try makeHarness { _ in true }
        let created = try harness.vault.createBundleCredential(.init(name: "Synthetic", components: [
            .init(name: "TOKEN", value: .text("synthetic-old"), delivery: .none),
        ]), using: .allow)
        let request = AgentTextWriteRequest(operationID: "denied", action: .delete(name: created.name))
        let ticket = try submitted(harness.vault.requestAgentTextWrite(request))
        XCTAssertNoThrow(try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
            requestID: ticket.requestID, capability: ticket.capability))
        _ = try harness.vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .deny)
        XCTAssertThrowsError(try harness.vault.commitAgentTextWrite(request, requestID: ticket.requestID,
                                                                     capability: ticket.capability))
        XCTAssertThrowsError(try harness.vault.frozenAgentWriteSummary(operationID: request.operationID,
            requestID: ticket.requestID, capability: ticket.capability))
    }
}
