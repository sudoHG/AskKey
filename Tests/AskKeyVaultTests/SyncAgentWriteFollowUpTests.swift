import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation
import XCTest
@testable import AskKeyVault

/// T8c items 28 and 29: an agent write refused for an open sync decision records one access result, and a
/// retransmission refused before approval ends the approval its first submission still waits on. Text writes,
/// organization and the legacy file write alike. Synthetic values only.
final class SyncAgentWriteFollowUpTests: SyncOutboundTestCase {
    private let source = Data(repeating: 7, count: 32)

    /// #455 Astra R2-2: a commit refused for a decision opened after approval records one result for the
    /// credential, the cancelled approval's, not that and a failure too.
    func testACommitRefusedForADecisionRecordsOneResult() throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let vault = library.vault
        let id = try library.create("SYNTHETIC-AGENT", .ask)
        try library.bind([id])
        for organize in [false, true] {
            let request = agentWrite("synthetic-refused-\(organize)", organize: organize)
            let ticket = try approve(vault, request)
            let before = try records(vault, id), deniedBefore = try records(vault, id, .denied)
            try vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [id])
            assertRefused(_ = try vault.commitAgentTextWrite(request, requestID: ticket.requestID, capability: ticket.capability),
                          "organize \(organize)", as: .credentialUnavailable)
            XCTAssertEqual(try records(vault, id) - before, 1, "organize \(organize): one result")
            XCTAssertEqual(try records(vault, id, .denied) - deniedBefore, 1, "organize \(organize): the cancelled approval's")
            try vault.removeSyncRestriction(.collision, source: source, credentialIDs: [id])
        }
    }

    /// #455 Astra R2-2, the legacy file write: one result as well.
    func testALegacyFileCommitRefusedForADecisionRecordsOneResult() async throws {
        let (library, macs) = try await makeMember()
        let (created, frozen) = try fileRotation(library)
        try confirm(library, try build(library, macs))
        let ticket = try library.vault.approvalRequests.submit(approval(created, frozen(nil)), trustedCredentialDeadline: .none)
        _ = try library.vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability,
                                                      decision: .once)
        let before = try records(library.vault, created.id), deniedBefore = try records(library.vault, created.id, .denied)
        try library.vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [created.id])
        XCTAssertThrowsError(try library.vault.commitAgentFileWrite(frozen(ticket))) {
            guard case VaultError.credentialUnavailable = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try records(library.vault, created.id) - before, 1)
        XCTAssertEqual(try records(library.vault, created.id, .denied) - deniedBefore, 1, "the cancelled approval's")
    }

    /// #455 Fable R1-10: a retransmitted write refused before approval because a decision opened since its first
    /// submission ends that submission's pending approval; an unrelated approval for the credential stays.
    func testARetransmissionRefusedForADecisionEndsItsOwnPendingApproval() throws {
        let library = try makeLibrary(approvals: BrokerApprovalStateMachine(authenticate: { _ in true }))
        let vault = library.vault
        let id = try library.create("SYNTHETIC-AGENT", .ask)
        try library.bind([id])
        for organize in [false, true] {
            let request = agentWrite("synthetic-retransmitted-\(organize)", organize: organize)
            guard case .submitted(let ticket) = try vault.requestAgentTextWrite(request) else {
                return XCTFail("organize \(organize): submitted")
            }
            let unrelated = try library.pendingApproval(id, "synthetic-read-\(organize)")
            try vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [id])
            assertRefused(_ = try vault.requestAgentTextWrite(request), "organize \(organize)", as: .credentialUnavailable)
            XCTAssertEqual(try vault.approvalRequests.status(requestID: ticket.requestID, capability: ticket.capability),
                           .cancelled, "organize \(organize): its own approval ends")
            XCTAssertEqual(try library.status(unrelated), .pending, "organize \(organize): an unrelated approval stays")
            try vault.removeSyncRestriction(.collision, source: source, credentialIDs: [id])
        }
    }

    /// #455 Fable R1-10, the legacy file write: its retransmission ends the pending approval too.
    func testALegacyFileRetransmissionRefusedForADecisionEndsItsOwnPendingApproval() async throws {
        let (library, macs) = try await makeMember()
        let (created, frozen) = try fileRotation(library)
        try confirm(library, try build(library, macs))
        let request = approval(created, frozen(nil))
        let ticket = try library.vault.submitFileWriteApprovalIfCurrent(credentialID: created.id,
                                                                        expectedPreviousDigest: created.contentDigest,
                                                                        request: request)
        try library.vault.addSyncRestriction(.collision(source: source, cap: .ask), credentialIDs: [created.id])
        XCTAssertThrowsError(try library.vault.submitFileWriteApprovalIfCurrent(
            credentialID: created.id, expectedPreviousDigest: created.contentDigest, request: request))
        XCTAssertEqual(try library.vault.approvalRequests.status(requestID: ticket.requestID, capability: ticket.capability),
                       .cancelled)
    }

    // MARK: Helpers

    private func agentWrite(_ operationID: String, organize: Bool) -> AgentTextWriteRequest {
        AgentTextWriteRequest(operationID: operationID, action: organize
            ? .organize([.createGroup("Synthetic"), .move(credential: "SYNTHETIC-AGENT", group: "Synthetic")])
            : .modify(name: "SYNTHETIC-AGENT", value: operationID))
    }

    private func approve(_ vault: Vault, _ request: AgentTextWriteRequest) throws -> AgentTextWriteSubmission {
        guard case let .submitted(ticket) = try vault.requestAgentTextWrite(request) else {
            throw VaultError.credentialUnavailable
        }
        _ = try vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .once)
        return ticket
    }

    /// The access records for the credential, or those with `result`.
    private func records(_ vault: Vault, _ id: String, _ result: CredentialAccessEvent.Result? = nil) throws -> Int {
        let all: [CredentialAccessEvent] = try vault.listCredentialAccessRecords()
        return all.filter { (event: CredentialAccessEvent) -> Bool in
            event.credentialID == id && (result == nil || event.result == result)
        }.count
    }

    /// A file credential and the frozen rotation of its bytes an agent asks for.
    private func fileRotation(_ library: SyncPermissionLibrary) throws
        -> (ManagedTextCredential, (BrokerApprovalTicket?) -> BrokerFrozenFile) {
        let created = try library.vault.createFileCredential(.init(
            name: "SYNTHETIC-KEY", snapshot: try FileImport.FrozenFile(originalFilename: "synthetic.pem",
                                                                      bytes: Data("synthetic-old".utf8))), using: .allow)
        let bytes = Data("synthetic-new".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let frozen = { (ticket: BrokerApprovalTicket?) in
            BrokerFrozenFile(operationID: "synthetic-rotation", credentialID: created.id, targetID: created.id,
                             operation: .modify, previousDigest: created.contentDigest, originalFilename: "synthetic.pem",
                             bytes: bytes, byteCount: bytes.count, digest: digest,
                             approvalRequestID: ticket?.requestID, approvalCapability: ticket?.capability)
        }
        return (created, frozen)
    }

    private func approval(_ created: ManagedTextCredential, _ frozen: BrokerFrozenFile) -> BrokerApprovalOperationRequest {
        .init(operationID: "synthetic-rotation", credentialID: created.id, targetID: created.id, operation: .modify,
              payloadDigest: frozen.approvalPayloadDigest)
    }
}
