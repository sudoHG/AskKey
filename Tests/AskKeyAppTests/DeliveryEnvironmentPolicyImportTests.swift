import CryptoKit
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyAppKit
@testable import AskKeyVault

/// An `.env` import keeps keys that would change how a process starts in the
/// App, on both import routes, so saving never refuses after authentication.
@MainActor
final class DeliveryEnvironmentPolicyImportTests: AskKeyAppTestCase {
    private static let pairs: [(name: String, value: String)] = [
        ("API_TOKEN", "synthetic-token"), ("node_options", "synthetic-options"),
        ("ENV", "synthetic-env"), ("PATH_TOKEN", "synthetic-path-token"),
    ]

    func testEnvKeysThatChangeHowAProcessStartsAreKeptInTheApp() {
        let components = FrozenFileImportMapping.components(fromEnv: Self.pairs)
        XCTAssertEqual(components.map(\.name), Self.pairs.map(\.name))
        XCTAssertEqual(components.map(\.value), Self.pairs.map { CredentialComponentValue.text($0.value) })
        XCTAssertEqual(components.map(\.delivery),
                       [.environmentVariable("API_TOKEN"), .none, .none, .environmentVariable("PATH_TOKEN")])
        XCTAssertNil(DeliveryEnvironmentPolicy.firstDenied(components.map(\.delivery)))
        XCTAssertEqual(FrozenFileImportMapping.components(fromEnv: []), [])
    }

    func testEditorImportKeepsExistingDeliveriesAndNewDeniedKeysInTheApp() throws {
        let fresh = CredentialEditorView.importedDrafts(Self.pairs)
        let keptInApp: CredentialComponentDelivery? = .some(.none)
        XCTAssertEqual(fresh.map(\.delivery), [nil, keptInApp, keptInApp, nil])
        XCTAssertEqual(fresh.map(FrozenEditorCopy.deliveryLabel(for:)),
                       ["API_TOKEN", FrozenEditorCopy.keepInAppLabel, FrozenEditorCopy.keepInAppLabel, "PATH_TOKEN"])

        let existing = try CredentialEditorComponentLoader.load([
            .init(name: "ENV", value: .text("synthetic-old-env"), delivery: .environmentVariable("APP_ENV")),
            .init(name: "API_TOKEN", value: .text("synthetic-old-token"), delivery: .environmentVariable("API_TOKEN")),
        ])
        let kept = try XCTUnwrap(CredentialEditorComponentValidation.inputs(
            CredentialEditorView.importedDrafts(Self.pairs, keeping: existing)))
        XCTAssertEqual(kept.map(\.delivery), [.environmentVariable("API_TOKEN"), .none,
                                              .environmentVariable("APP_ENV"), .environmentVariable("PATH_TOKEN")])
    }

    func testCreatingOrReplacingFromAnEnvIsNeverRefused() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyDeliveryPolicyImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let vault = Vault(store: try VaultStore(path: directory.appendingPathComponent("vault.db").path),
                          key: SymmetricKey(size: .bits256))
        try vault.beginManagementSession(using: .allow)

        let pairs: [(name: String, value: String)] = [
            ("ENV", "synthetic-new-env"), ("PATH", "synthetic-path"),
            ("API_TOKEN", "synthetic-new-token"), ("NODE_OPTIONS", "synthetic-options"),
        ]
        let created = try vault.createBundleCredential(
            .init(name: "Imported", components: FrozenFileImportMapping.components(fromEnv: pairs)), using: .allow)
        XCTAssertEqual(created.components.map(\.delivery), [.none, .none, .environmentVariable("API_TOKEN"), .none])
        XCTAssertNil(created.deniedDeliveryMapping)

        // An existing item keeps its delivery, even one delivery refuses; a new
        // key never takes over the mapping of an item the import removes.
        let record = try vault.preparedBundleRecord(from: .init(name: "Service", components: [
            .init(name: "ENV", value: .text("synthetic-old-env"), delivery: .environmentVariable("ENV")),
            .init(name: "A", value: .text("synthetic-old-a"), delivery: .environmentVariable("PATH")),
            .init(name: "API_TOKEN", value: .text("synthetic-old-token")),
        ]), id: UUID().uuidString, key: try vault.requireKey(), existing: nil)
        let tag = try vault.store.insertCredential(record)
        let replaced = try vault.replaceImportedBundleCredential(
            id: record.id, expectedTag: tag, components: FrozenFileImportMapping.components(fromEnv: pairs),
            using: .allow)
        XCTAssertEqual(replaced.components.map(\.name), ["ENV", "PATH", "API_TOKEN", "NODE_OPTIONS"])
        XCTAssertEqual(replaced.components.map(\.delivery),
                       [.environmentVariable("ENV"), .none, .environmentVariable("API_TOKEN"), .none])
        XCTAssertEqual(replaced.deniedDeliveryMapping, "ENV")
    }
}
