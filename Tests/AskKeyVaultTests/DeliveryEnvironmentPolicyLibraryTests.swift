import Foundation
import GRDB
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// Libraries and backups that already hold a denied mapping keep it and stay
/// usable for everything else; only delivery of that credential is refused.
final class DeliveryEnvironmentPolicyLibraryTests: DeliveryEnvironmentPolicyTestCase {
    func testPre0003LibraryWithDeniedMappingsOpensAndBackfillsWithAgentAccessOpen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyDeliveryPolicyLegacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let key = VaultCrypto.generateKey()
        let source = try VaultStore(path: directory.appendingPathComponent("source.db").path)
        defer { try? source.close() }
        let preparing = Vault(store: source, key: key)
        let records = [
            try preparing.preparedRecord(from: .init(name: "Text", value: "synthetic-text", environmentVariable: "PATH"),
                                         id: UUID().uuidString, key: key, existing: nil),
            try preparing.preparedBundleRecord(from: .init(name: "Bundle", components: [
                .init(name: "Token", value: .text("synthetic-token"), delivery: .environmentVariable("BUNDLE_TOKEN")),
                .init(name: "Script", value: .text("synthetic-script"), delivery: .temporaryFile("BASH_ENV")),
            ]), id: UUID().uuidString, key: key, existing: nil),
            try preparing.preparedRecord(from: .init(name: "Ordinary", value: "synthetic-ordinary",
                                                     environmentVariable: "ORDINARY_TOKEN", permission: .allowed),
                                         id: UUID().uuidString, key: key, existing: nil),
        ]

        // The library as v0.3.2 left it: schema 0002, no component metadata.
        let url = directory.appendingPathComponent("v032.db")
        let database = try DatabaseQueue(path: url.path)
        try CurrentLibrarySchema.migrator().migrate(database, upTo: CurrentLibrarySchema.dropLegacyTablesIdentifier)
        try database.write { db in
            for var record in records {
                record.encryptedComponentMetadata = nil
                record.includesComponentMetadataColumn = false
                try CredentialRecordAuthentication.seal(record, using: key).insert(db)
            }
        }
        try database.close()

        let store = try VaultStore(path: url.path, authenticationKey: key)
        defer { try? store.close() }
        let vault = Vault(store: store, key: key)
        XCTAssertNil(vault.componentMetadataIssue)
        XCTAssertFalse(try vault.agentAccessPolicyState().isPaused)
        XCTAssertFalse(try vault.agentAccessPolicyState().needsRecovery)
        XCTAssertTrue(try store.fetchAllCredentialsIncludingRecycled().allSatisfy { $0.encryptedComponentMetadata != nil })
        let catalog = try vault.brokerCredentialCatalog()
        XCTAssertEqual(catalog.map(\.name), ["Bundle", "Ordinary", "Text"])
        XCTAssertEqual(catalog.first { $0.name == "Text" }?.environmentVariable, "PATH")
        XCTAssertEqual(catalog.first { $0.name == "Bundle" }?.components?.map(\.delivery),
                       [.environmentVariable("BUNDLE_TOKEN"), .temporaryFile("BASH_ENV")])
        try vault.beginManagementSession(using: .allow)
        XCTAssertEqual(try vault.listTextCredentials().map(\.deniedDeliveryMapping), ["BASH_ENV", nil, "PATH"])

        let ordinary = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: ["Ordinary"])
        guard case .resolved(let credentials, _, let lease) = try vault.brokerTextCredentials(for: ordinary,
                                                                                              cancellation: .init()) else {
            return XCTFail("a credential without a denied mapping is delivered as before")
        }
        lease?.finish()
        lease?.cleanup()
        XCTAssertEqual(credentials, [.init(environmentVariable: "ORDINARY_TOKEN", value: "synthetic-ordinary")])
        for names in [["Ordinary", "Text"], ["Bundle"]] {
            let request = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: names)
            XCTAssertThrowsError(try vault.brokerTextCredentials(for: request, cancellation: .init()), "\(names)") {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping, "\(names)")
            }
        }
        XCTAssertEqual(vault.approvalRequests.pendingRequests(), [])
    }

    func testBackupRoundTripKeepsDeniedMappingsAndThePreviewListsThem() throws {
        let source = try makeLibrary()
        try storeExisting(.init(name: "Hooks", components: [
            .init(name: "Pager", value: .text("synthetic-pager"), delivery: .environmentVariable("PAGER")),
            .init(name: "Token", value: .text("synthetic-token"), delivery: .environmentVariable("HOOKS_TOKEN")),
        ], permission: .allowed), in: source)
        let text = try source.vault.createTextCredential(.init(name: "Legacy Text", value: "synthetic-legacy",
                                                               environmentVariable: "LEGACY_TOKEN"), using: .allow)
        try storeExistingMapping("NODE_OPTIONS", on: text.id, in: source)
        _ = try source.vault.createTextCredential(.init(name: "Ordinary", value: "synthetic-ordinary",
                                                        environmentVariable: "ORDINARY_TOKEN"), using: .allow)
        let export = try source.vault.exportBackup(using: .allow)

        let target = try makeLibrary()
        let plan = try target.vault.planBackupImport(export.fileBytes, recoveryKey: export.recoveryKey.groupedText,
                                                     renameSuffix: backupRenameSuffix)
        XCTAssertEqual(plan.additions.map(\.name), ["Hooks", "Legacy Text", "Ordinary"])
        XCTAssertEqual(plan.additions.map(\.deniedMapping), ["PAGER", "NODE_OPTIONS", nil])
        let result = try target.vault.commitBackupImport(plan, using: .allow)
        XCTAssertEqual(result.additions, plan.additions)

        let sourceView = try BackupImportLibraryView(source.vault)
        let targetView = try BackupImportLibraryView(target.vault)
        XCTAssertEqual(targetView.active.map(\.components), sourceView.active.map(\.components))
        XCTAssertEqual(targetView.active.map(\.environmentVariable), sourceView.active.map(\.environmentVariable))
        XCTAssertEqual(try target.vault.listTextCredentials().map(\.deniedDeliveryMapping), ["PAGER", "NODE_OPTIONS", nil])

        for name in ["Hooks", "Legacy Text"] {
            let request = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: [name])
            XCTAssertThrowsError(try target.vault.brokerTextCredentials(for: request, cancellation: .init()), name) {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping, name)
            }
        }
        XCTAssertEqual(target.vault.approvalRequests.pendingRequests(), [])

        // Exported again, the imported credentials still carry the mappings.
        let reexport = try target.vault.exportBackup(using: .allow)
        let third = try makeLibrary()
        let replan = try third.vault.planBackupImport(reexport.fileBytes, recoveryKey: reexport.recoveryKey.groupedText,
                                                      renameSuffix: backupRenameSuffix)
        XCTAssertEqual(replan.additions.map(\.deniedMapping), ["PAGER", "NODE_OPTIONS", nil])
    }
}
