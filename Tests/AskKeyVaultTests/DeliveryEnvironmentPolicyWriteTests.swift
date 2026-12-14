import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// Every write that sets or replaces a delivery mapping refuses a denied
/// name; a mapping the credential already has is carried (ADR 0017).
final class DeliveryEnvironmentPolicyWriteTests: DeliveryEnvironmentPolicyTestCase {

    func testCreationRefusesDeniedMappingsForTextFileAndBundleCredentials() throws {
        let library = try makeLibrary()
        let vault = library.vault
        assertDenied("NODE_OPTIONS") {
            _ = try vault.createTextCredential(.init(name: "Text", value: "synthetic", environmentVariable: "NODE_OPTIONS"),
                                               using: .allow)
        }
        assertDenied("dyld_insert_libraries") {
            _ = try vault.createFileCredential(.init(name: "File", snapshot: try self.fileSnapshot(),
                                                     environmentVariable: "dyld_insert_libraries"), using: .allow)
        }
        for delivery in [CredentialComponentDelivery.environmentVariable("Path"), .temporaryFile("BASH_ENV")] {
            assertDenied(delivery.environmentVariable!) {
                _ = try vault.createBundleCredential(.init(name: "Bundle", components: [
                    .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("SYNTHETIC_TOKEN")),
                    .init(name: "Other", value: .text("synthetic"), delivery: delivery),
                ]), using: .allow)
            }
        }
        // A component left to its default delivery maps to its own name.
        assertDenied("EDITOR") {
            _ = try vault.createBundleCredential(.init(name: "Bundle", components: [
                .init(name: "EDITOR", value: .text("synthetic")),
            ]), using: .allow)
        }
        XCTAssertEqual(try vault.listTextCredentials(), [])

        _ = try vault.createTextCredential(.init(name: "Text", value: "synthetic", environmentVariable: "HOME"), using: .allow)
        _ = try vault.createFileCredential(.init(name: "File", snapshot: try fileSnapshot(),
                                                 environmentVariable: "KUBECONFIG"), using: .allow)
        _ = try vault.createBundleCredential(.init(name: "Bundle", components: [
            .init(name: "Token", value: .text("synthetic"), delivery: .temporaryFile("AWS_CONFIG_FILE")),
        ]), using: .allow)
        XCTAssertEqual(try vault.listTextCredentials().count, 3)
    }

    func testEditsRefuseANewDeniedMappingAndCarryAnExistingOne() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let text = try vault.createTextCredential(.init(name: "Text", value: "synthetic-old", environmentVariable: "TOKEN"),
                                                  using: .allow)
        assertDenied("PYTHONPATH") {
            _ = try vault.updateTextCredential(id: text.id, .init(name: "Text", value: "synthetic-new",
                                                                    environmentVariable: "PYTHONPATH"), using: .allow)
        }
        XCTAssertEqual(try vault.revealTextCredential(id: text.id, using: .allow).value, "synthetic-old")

        let file = try vault.createFileCredential(.init(name: "File", snapshot: try fileSnapshot(),
                                                        environmentVariable: "FILE_PATH"), using: .allow)
        assertDenied("LD_PRELOAD") {
            _ = try vault.updateFileCredential(id: file.id, .init(name: "File", environmentVariable: "LD_PRELOAD"),
                                               using: .allow)
        }

        let bundle = try vault.createBundleCredential(.init(name: "Bundle", components: [
            .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("TOKEN")),
        ]), using: .allow)
        assertDenied("GIT_SSH_COMMAND") {
            _ = try vault.updateBundleCredential(id: bundle.id, .init(name: "Bundle", components: [
                .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("TOKEN")),
                .init(name: "Command", value: .text("synthetic"), delivery: .environmentVariable("GIT_SSH_COMMAND")),
            ]), using: .allow)
        }

        // A mapping the credential already has is kept through an edit of its
        // value; changing that mapping to another denied form is refused.
        try storeExistingMapping("PATH", on: text.id, in: library)
        _ = try vault.updateTextCredential(id: text.id, .init(name: "Text", value: "synthetic-rotated",
                                                                environmentVariable: "PATH"), using: .allow)
        XCTAssertEqual(try vault.revealTextCredential(id: text.id, using: .allow).value, "synthetic-rotated")
        XCTAssertEqual(try vault.listTextCredentials().first { $0.id == text.id }?.deniedDeliveryMapping, "PATH")
        try storeExistingMapping("DYLD_INSERT_LIBRARIES", on: file.id, in: library)
        _ = try vault.updateFileCredential(id: file.id, .init(name: "File Renamed", snapshot: try fileSnapshot(),
                                                              environmentVariable: "DYLD_INSERT_LIBRARIES"), using: .allow)
        let existing = try storeExisting(.init(name: "Existing", components: [
            .init(name: "Script", value: .text("synthetic"), delivery: .temporaryFile("BASH_ENV")),
        ]), in: library)
        _ = try vault.updateBundleCredential(id: existing, .init(name: "Existing", components: [
            .init(name: "Script", value: .text("synthetic-rotated"), delivery: .temporaryFile("BASH_ENV")),
        ]), using: .allow)
        assertDenied("BASH_ENV") {
            _ = try vault.updateBundleCredential(id: existing, .init(name: "Existing", components: [
                .init(name: "Script", value: .text("synthetic"), delivery: .environmentVariable("BASH_ENV")),
            ]), using: .allow)
        }
        // The mapping belongs to its item: it cannot move to a renamed or another item.
        for components in [
            [CredentialComponentInput(name: "Hook", value: .text("synthetic"), delivery: .temporaryFile("BASH_ENV"))],
            [.init(name: "Script", value: .text("synthetic"), delivery: .none),
             .init(name: "Other", value: .text("synthetic-other"), delivery: .temporaryFile("BASH_ENV"))],
        ] {
            assertDenied("BASH_ENV") {
                _ = try vault.updateBundleCredential(id: existing, .init(name: "Existing", components: components),
                                                     using: .allow)
            }
        }
        // The same item under another case of its name is still that item.
        _ = try vault.updateBundleCredential(id: existing, .init(name: "Existing", components: [
            .init(name: "SCRIPT", value: .text("synthetic-again"), delivery: .temporaryFile("BASH_ENV")),
        ]), using: .allow)
        _ = try vault.updateBundleCredential(id: existing, .init(name: "Existing", components: [
            .init(name: "Script", value: .text("synthetic"), delivery: .temporaryFile("SCRIPT_FILE")),
        ]), using: .allow)
        XCTAssertNil(try vault.listTextCredentials().first { $0.id == existing }?.deniedDeliveryMapping)
    }

    func testImportReplacementRefusesANewDeniedItemAndKeepsExistingDeliveries() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let credential = try vault.createBundleCredential(.init(name: "Service", components: [
            .init(name: "TOKEN", value: .text("synthetic-old"), delivery: .environmentVariable("SERVICE_TOKEN")),
        ]), using: .allow)
        assertDenied("NODE_OPTIONS") {
            _ = try vault.replaceImportedBundleCredential(id: credential.id, components: [
                .init(name: "TOKEN", value: .text("synthetic-new")),
                .init(name: "NODE_OPTIONS", value: .text("synthetic-options")),
            ], using: .allow)
        }
        XCTAssertEqual(try vault.revealTextCredential(id: credential.id, using: .allow).components.map(\.name), ["TOKEN"])
        _ = try vault.replaceImportedBundleCredential(id: credential.id, components: [
            .init(name: "TOKEN", value: .text("synthetic-new")),
            .init(name: "NODE_OPTIONS", value: .text("synthetic-options"), delivery: .none),
        ], using: .allow)

        // An item that already maps to a denied name keeps that delivery when
        // its value is replaced.
        let existing = try storeExisting(.init(name: "Existing", components: [
            .init(name: "PAGER", value: .text("synthetic-old")),
        ]), in: library)
        let replaced = try vault.replaceImportedBundleCredential(id: existing, components: [
            .init(name: "PAGER", value: .text("synthetic-new"), delivery: .none),
        ], using: .allow)
        XCTAssertEqual(replaced.components.map(\.delivery), [.environmentVariable("PAGER")])
        XCTAssertEqual(replaced.deniedDeliveryMapping, "PAGER")

        // A new item never takes over the denied mapping of an item the import removes.
        let mover = try storeExisting(.init(name: "Mover", components: [
            .init(name: "A", value: .text("synthetic-a"), delivery: .environmentVariable("PATH")),
        ]), in: library)
        assertDenied("PATH") {
            _ = try vault.replaceImportedBundleCredential(id: mover, components: [
                .init(name: "PATH", value: .text("synthetic-path")),
            ], using: .allow)
        }
        XCTAssertEqual(try vault.revealTextCredential(id: mover, using: .allow).components.map(\.name), ["A"])
    }

    func testAgentWritesRefuseDeniedMappingsAtFreezeWithoutAnApproval() throws {
        let library = try makeLibrary()
        let vault = library.vault
        let create = AgentTextWriteRequest(operationID: "denied-create", action: .createBundle(name: "Agent", components: [
            .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("SYNTHETIC_TOKEN")),
            .init(name: "Options", value: .text("synthetic"), delivery: .environmentVariable("java_tool_options")),
        ]))
        XCTAssertThrowsError(try vault.requestAgentTextWrite(create)) {
            XCTAssertEqual($0 as? BrokerApprovalError, .invalidRequest)
        }
        let createFile = AgentTextWriteRequest(operationID: "denied-file", action: .createBundle(name: "Agent", components: [
            .init(name: "Script", value: .text("synthetic"), delivery: .temporaryFile("ENV")),
        ]))
        XCTAssertThrowsError(try vault.requestAgentTextWrite(createFile)) {
            XCTAssertEqual($0 as? BrokerApprovalError, .invalidRequest)
        }

        _ = try vault.createBundleCredential(.init(name: "Service", components: [
            .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("SERVICE_TOKEN")),
        ]), using: .allow)
        let modify = AgentTextWriteRequest(operationID: "denied-modify", action: .modifyBundle(name: "Service", changes: [
            .upsert(.init(name: "Token", value: .text("synthetic-new"), delivery: .environmentVariable("GIT_CONFIG_GLOBAL"))),
        ]))
        XCTAssertThrowsError(try vault.requestAgentTextWrite(modify)) {
            XCTAssertEqual($0 as? BrokerApprovalError, .invalidRequest)
        }
        XCTAssertEqual(vault.approvalRequests.pendingRequests(), [])
        XCTAssertNil(vault.agentTextWrites.entry(operationID: "denied-modify"))

        let existing = try storeExisting(.init(name: "Existing", components: [
            .init(name: "Token", value: .text("synthetic"), delivery: .environmentVariable("SSH_ASKPASS")),
        ]), in: library)
        // An agent cannot move that mapping to another item.
        let move = AgentTextWriteRequest(operationID: "denied-move", action: .modifyBundle(name: "Existing", changes: [
            .remove("Token"),
            .upsert(.init(name: "Helper", value: .text("synthetic-new"), delivery: .environmentVariable("SSH_ASKPASS"))),
        ]))
        XCTAssertThrowsError(try vault.requestAgentTextWrite(move)) {
            XCTAssertEqual($0 as? BrokerApprovalError, .invalidRequest)
        }
        XCTAssertEqual(vault.approvalRequests.pendingRequests(), [])

        // Rotating the value of the item that already has it asks, commits
        // and keeps the mapping, which delivery still refuses.
        let rotate = AgentTextWriteRequest(operationID: "rotate", action: .modifyBundle(name: "Existing", changes: [
            .upsert(.init(name: "Token", value: .text("synthetic-new"), delivery: .environmentVariable("SSH_ASKPASS"))),
        ]))
        guard case .submitted(let submission) = try vault.requestAgentTextWrite(rotate) else {
            return XCTFail("an unchanged mapping is carried")
        }
        XCTAssertEqual(submission.state, .pending)
        _ = try vault.approvalRequests.decide(requestID: submission.requestID, capability: submission.capability,
                                              decision: .once)
        _ = try vault.commitAgentTextWrite(rotate, requestID: submission.requestID, capability: submission.capability)
        let rotated = try vault.revealTextCredential(id: existing, using: .allow)
        XCTAssertEqual(rotated.components.count, 1)
        XCTAssertEqual(rotated.components.first?.value, .text("synthetic-new"))
        XCTAssertEqual(rotated.components.map(\.delivery), [.environmentVariable("SSH_ASKPASS")])
        let run = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: ["Existing"])
        XCTAssertThrowsError(try vault.brokerTextCredentials(for: run, cancellation: .init())) {
            XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping)
        }
    }

    private func fileSnapshot() throws -> FileImport.FrozenFile {
        try FileImport.FrozenFile(originalFilename: "synthetic.pem", bytes: Data("synthetic".utf8))
    }

    private func assertDenied(_ name: String, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), name, file: file, line: line) {
            XCTAssertEqual($0 as? DeliveryEnvironmentPolicy.DeniedMapping, .init(name: name), file: file, line: line)
        }
    }
}
