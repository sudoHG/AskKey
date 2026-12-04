import CryptoKit
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// Replacing a credential from an import changes values only: permission,
/// expiry and each existing item's delivery and masking stay.
final class ImportReplacementTests: AgentTextWriteTestSupport {
    private let expiry = Date(timeIntervalSinceNow: 30 * 24 * 60 * 60)

    /// Imports carry no delivery choice, so every item arrives with the default.
    private func imported(_ names: [String]) -> [CredentialComponentInput] {
        names.map { .init(name: $0, value: .text("synthetic-new-\($0)")) }
    }

    func testReplacementKeepsPermissionExpiryAndKeepInAppOnlyAndDeliversOnlyMappedItems() throws {
        let harness = try makeHarness { _ in true }
        let created = try harness.vault.createBundleCredential(.init(
            name: "Prod",
            components: [
                .init(name: "API_KEY", value: .text("synthetic-old"), delivery: .environmentVariable("API_KEY"), masked: false),
                .init(name: "ROOT_PASSWORD", value: .text("synthetic-old-root"), delivery: .none),
                .init(name: "CERT", value: .text("synthetic-old-cert"), delivery: .temporaryFile("CERT_PATH")),
            ],
            permission: .allowed,
            expiresAt: expiry
        ), using: .allow)

        _ = try harness.vault.replaceImportedBundleCredential(
            id: created.id, components: imported(["API_KEY", "ROOT_PASSWORD", "CERT", "NEW_TOKEN"]), using: .allow)

        let result = try harness.vault.revealTextCredential(id: created.id, using: .allow)
        XCTAssertEqual(result.permission, .allowed)
        XCTAssertEqual(result.expiresAt, created.expiresAt)
        XCTAssertEqual(result.components.map(\.name), ["API_KEY", "ROOT_PASSWORD", "CERT", "NEW_TOKEN"])
        XCTAssertEqual(result.components.map(\.delivery), [
            .environmentVariable("API_KEY"), .none, .temporaryFile("CERT_PATH"), .environmentVariable("NEW_TOKEN"),
        ])
        XCTAssertEqual(result.components.map(\.masked), [false, true, true, true])
        XCTAssertEqual(result.components.first?.value, .text("synthetic-new-API_KEY"))

        let request = BrokerTextRunRequest(operationID: UUID().uuidString, command: ["/usr/bin/true"], credentialNames: ["Prod"])
        guard case .resolved(let credentials, _, let lease) = try harness.vault.brokerTextCredentials(for: request, cancellation: .init()) else {
            return XCTFail("An Allow credential resolves without approval")
        }
        defer { lease?.finish(); lease?.cleanup() }
        let delivered = Dictionary(uniqueKeysWithValues: credentials.map { ($0.environmentVariable, $0.value) })
        XCTAssertEqual(delivered["API_KEY"], "synthetic-new-API_KEY")
        XCTAssertEqual(delivered["NEW_TOKEN"], "synthetic-new-NEW_TOKEN")
        XCTAssertNil(delivered["ROOT_PASSWORD"], "Keep in App Only survives a replacement")
        XCTAssertFalse(credentials.contains { $0.value == "synthetic-new-ROOT_PASSWORD" })
    }

    func testChangesListNewItemsAndDeliveryChangesOnly() throws {
        let existing = ManagedTextCredential(
            id: "synthetic", name: "Prod", value: nil, usageInstructions: "", privateNotes: nil, groupName: nil,
            environmentVariable: nil, permission: .allowed, expiresAt: nil, payloadKind: .bundle,
            originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
            components: [
                .init(name: "api_key", value: nil, delivery: .environmentVariable("API_KEY")),
                .init(name: "ROOT_PASSWORD", value: nil, delivery: .none),
                .init(name: "FILE", value: nil, delivery: .environmentVariable("FILE_CONTENT")),
                .init(name: "ALIAS", value: nil, delivery: .environmentVariable("TOKEN")),
            ]
        )
        let file = CredentialComponentInput(name: "FILE", value: .file(filename: "synthetic.pem", bytes: Data("synthetic".utf8)))
        let incoming = imported(["API_KEY", "ROOT_PASSWORD", "ALIAS", "TOKEN", "NEW"]) + [file]

        XCTAssertEqual(CredentialImportReplacement.changes(incoming, replacing: existing), [
            // Its default variable is kept by ALIAS, so the new item stays in the App.
            .init(name: "TOKEN", delivery: .none, isNew: true),
            .init(name: "NEW", delivery: .environmentVariable("NEW"), isNew: true),
            // A file cannot use an environment variable; its path takes that variable.
            .init(name: "FILE", delivery: .temporaryFile("FILE_CONTENT"), isNew: false),
        ])
        XCTAssertNoThrow(try CredentialBundleValidator.validatedComponents(
            CredentialImportReplacement.components(incoming, replacing: existing.components)))
    }

    func testSingleTextCredentialIsReplacedAsItsMappedItem() throws {
        let harness = try makeHarness { _ in true }
        let created = try harness.vault.createTextCredential(
            .init(name: "Legacy", value: "synthetic-old", environmentVariable: "API_KEY", permission: .allowed), using: .allow)
        let listed = try XCTUnwrap(harness.vault.listTextCredentials().first { $0.id == created.id })
        XCTAssertEqual(CredentialImportReplacement.changes(imported(["API_KEY", "EXTRA"]), replacing: listed), [
            .init(name: "EXTRA", delivery: .environmentVariable("EXTRA"), isNew: true),
        ])
        let unmapped = try harness.vault.createTextCredential(.init(name: "Unmapped", value: "synthetic"), using: .allow)
        _ = try harness.vault.replaceImportedBundleCredential(id: unmapped.id, components: imported(["VALUE"]), using: .allow)
        let replaced = try harness.vault.revealTextCredential(id: unmapped.id, using: .allow)
        XCTAssertEqual(replaced.payloadKind, .bundle)
        XCTAssertEqual(replaced.components.map(\.delivery), [.none], "An unmapped value stays in the App")
    }
}
