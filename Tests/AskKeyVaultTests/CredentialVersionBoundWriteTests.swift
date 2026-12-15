import AskKeyBroker
import Foundation
import XCTest
@testable import AskKeyVault

/// Management writes bound to the row authentication tag their view loaded
/// (credential-sync spec → Permissions): a write against a row that changed
/// since then fails with `credentialChanged` and writes nothing.
final class CredentialVersionBoundWriteTests: XCTestCase {
    private var libraries: [AgentAccessPolicyLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    private func makeVault() throws -> Vault {
        let library = try AgentAccessPolicyLibrary()
        libraries.append(library)
        try library.vault.beginManagementSession(using: .allow)
        return library.vault
    }

    private func assertChanged(_ write: @autoclosure () throws -> Void, _ name: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try write(), name, file: file, line: line) {
            guard case VaultError.credentialChanged = $0 else {
                return XCTFail("\(name): expected credentialChanged, got \($0)", file: file, line: line)
            }
        }
    }

    private func listed(_ vault: Vault, _ id: String) throws -> ManagedTextCredential {
        let all = try vault.listTextCredentials() + vault.listRecycledTextCredentials()
        return try XCTUnwrap(all.first { $0.id == id })
    }

    /// Another writer's change, as a remote version applying would make it.
    private func changeBehindTheView(_ vault: Vault, _ id: String) throws {
        let current = try XCTUnwrap(try vault.store.credentialRowTag(id: id))
        try vault.performCredentialMutation(id: id, gate: .background, expectedTag: current) {
            let records = try vault.store.fetchAllCredentialsIncludingRecycled()
            var record = try XCTUnwrap(records.first { $0.id == id })
            record.encryptedUsageInstructions = try VaultCrypto.encrypt("changed elsewhere", using: vault.requireKey())
            try vault.store.updateCredential(record)
        }
    }

    func testAStaleEditorNeverWritesAnOldPermissionBack() throws {
        let vault = try makeVault()
        let created = try vault.createTextCredential(
            .init(name: "Synthetic Deploy", value: "synthetic-value", permission: .allowed), using: .allow)
        let editorLoaded = try listed(vault, created.id)
        let inspectorLoaded = try listed(vault, created.id)
        try vault.updateCredentialPermission(id: created.id, expectedTag: inspectorLoaded.rowTag,
                                             permission: .hidden, using: .allow)

        assertChanged(try vault.updateCredentialMetadata(
            id: created.id, expectedTag: editorLoaded.rowTag, name: "Synthetic Deploy", usageInstructions: "",
            groupName: nil, permission: .allowed, expiresAt: nil, using: .allow), "metadata save")
        assertChanged(_ = try vault.updateTextCredential(
            id: created.id, expectedTag: editorLoaded.rowTag,
            .init(name: "Synthetic Deploy", value: "synthetic-other", permission: .allowed), using: .allow),
            "contents save")
        XCTAssertEqual(try listed(vault, created.id).permission, .hidden)
        XCTAssertEqual(try vault.revealTextCredential(id: created.id, using: .allow).value, "synthetic-value")

        let reopened = try listed(vault, created.id)
        try vault.updateCredentialMetadata(
            id: created.id, expectedTag: reopened.rowTag, name: "Synthetic Deploy", usageInstructions: "",
            groupName: nil, permission: .allowed, expiresAt: nil, using: .allow)
        XCTAssertEqual(try listed(vault, created.id).permission, .allowed)
    }

    func testEveryManagementWriteNamingACredentialIsBoundToTheRowItsViewLoaded() throws {
        let vault = try makeVault()
        let file = try FileImport.FrozenFile(originalFilename: "synthetic.pem", bytes: Data("synthetic-file".utf8))
        let bundle = [CredentialComponentInput(name: "API_KEY", value: .text("synthetic-bundle"))]
        enum Kind { case text, bundle, file }
        typealias Write = (_ id: String, _ tag: CredentialRowTag) throws -> Void
        let writes: [(name: String, kind: Kind, recycled: Bool, write: Write)] = [
            ("editor save, text", .text, false, { id, tag in
                _ = try vault.updateTextCredential(id: id, expectedTag: tag,
                                                   .init(name: "Text Edited", value: "synthetic-new"), using: .allow)
            }),
            ("editor save, bundle", .bundle, false, { id, tag in
                _ = try vault.updateBundleCredential(id: id, expectedTag: tag,
                                                     .init(name: "Bundle Edited", components: bundle), using: .allow)
            }),
            ("editor save, file", .file, false, { id, tag in
                _ = try vault.updateFileCredential(id: id, expectedTag: tag, .init(name: "File Edited"), using: .allow)
            }),
            ("editor metadata save", .text, false, { id, tag in
                try vault.updateCredentialMetadata(id: id, expectedTag: tag, name: "Metadata Edited",
                                                   usageInstructions: "", groupName: "Synthetic Group",
                                                   permission: .allowed, expiresAt: nil, using: .allow)
            }),
            ("import replacement", .bundle, false, { id, tag in
                _ = try vault.replaceImportedBundleCredential(id: id, expectedTag: tag, components: bundle,
                                                              using: .allow)
            }),
            ("inspector permission", .text, false, { id, tag in
                try vault.updateCredentialPermission(id: id, expectedTag: tag, permission: .hidden, using: .allow)
            }),
            ("group assignment", .text, false, { id, tag in
                try vault.updateCredentialGroup(id: id, expectedTag: tag, groupName: "Synthetic Group", using: .allow)
            }),
            ("recycle", .text, false, { id, tag in
                try vault.deleteTextCredential(id: id, expectedTag: tag, using: .allow)
            }),
            ("restore", .text, true, { id, tag in
                try vault.restoreRecycledTextCredential(id: id, expectedTag: tag, using: .allow)
            }),
            ("permanent delete", .text, true, { id, tag in
                try vault.permanentlyDeleteRecycledTextCredential(id: id, expectedTag: tag, using: .allow)
            }),
        ]
        for (index, (name, kind, recycled, write)) in writes.enumerated() {
            let credentialName = "Synthetic \(index)"
            let created: ManagedTextCredential
            switch kind {
            case .text:
                created = try vault.createTextCredential(.init(name: credentialName, value: "synthetic"), using: .allow)
            case .bundle:
                created = try vault.createBundleCredential(.init(name: credentialName, components: bundle),
                                                           using: .allow)
            case .file:
                created = try vault.createFileCredential(.init(name: credentialName, snapshot: file), using: .allow)
            }
            if recycled { try vault.deleteTextCredential(id: created.id, expectedTag: created.rowTag, using: .allow) }
            let loaded = try listed(vault, created.id)
            try changeBehindTheView(vault, created.id)
            let stored = try vault.store.credentialRowTag(id: created.id)
            XCTAssertNotEqual(stored, loaded.rowTag, name)

            assertChanged(try write(created.id, loaded.rowTag), name)
            XCTAssertEqual(try vault.store.credentialRowTag(id: created.id), stored, "\(name) wrote nothing")

            let reloaded = try listed(vault, created.id)
            XCTAssertNoThrow(try write(created.id, reloaded.rowTag), name)
            XCTAssertNotEqual(try vault.store.credentialRowTag(id: created.id), stored, "\(name) wrote")
        }
    }

    /// The comparison happens inside the gate: a save that queued behind a change
    /// with the tag it loaded before that change is refused once it runs.
    func testAManagementWriteThatWentStaleWhileQueuedIsRefused() throws {
        let vault = try makeVault()
        let created = try vault.createTextCredential(
            .init(name: "Synthetic Queued", value: "synthetic-value", permission: .allowed), using: .allow)
        let loaded = try listed(vault, created.id)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let change = ConcurrentWork {
            try vault.performCredentialMutation(id: created.id, gate: .background, expectedTag: loaded.rowTag) {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
                var record = try XCTUnwrap(try vault.store.fetchCredential(id: created.id))
                record.encryptedUsageInstructions = try VaultCrypto.encrypt("changed elsewhere", using: vault.requireKey())
                try vault.store.updateCredential(record)
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let save = ConcurrentWork {
            try vault.updateCredentialPermission(id: created.id, expectedTag: loaded.rowTag, permission: .hidden,
                                                 using: .allow)
        }
        XCTAssertTrue(save.started())
        XCTAssertFalse(save.finished(within: 0.3), "the save waits behind the change")
        release.signal()
        XCTAssertNoThrow(try change.get(within: 5))
        XCTAssertThrowsError(try save.get(within: 5)) {
            guard case VaultError.credentialChanged = $0 else { return XCTFail("expected credentialChanged, got \($0)") }
        }
        let after = try listed(vault, created.id)
        XCTAssertEqual(after.permission, .allowed, "the queued save wrote nothing")
        XCTAssertEqual(after.usageInstructions, "changed elsewhere", "the change it queued behind is kept")
    }

    func testWritesReturnTheTagOfTheRowTheyStored() throws {
        let vault = try makeVault()
        let created = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic"), using: .allow)
        XCTAssertNotEqual(created.rowTag, .unloaded)
        XCTAssertEqual(try listed(vault, created.id).rowTag, created.rowTag)
        let updated = try vault.updateTextCredential(id: created.id, expectedTag: created.rowTag,
                                                     .init(name: "Synthetic", value: "synthetic-2"), using: .allow)
        XCTAssertNotEqual(updated.rowTag, created.rowTag)
        XCTAssertEqual(try listed(vault, created.id).rowTag, updated.rowTag)
        XCTAssertEqual(try vault.revealTextCredential(id: created.id, using: .allow).rowTag, updated.rowTag)
        try vault.deleteTextCredential(id: created.id, expectedTag: updated.rowTag, using: .allow)
    }

    func testAProjectionThatDidNotComeFromTheVaultOrAMissingRowIsRefused() throws {
        let vault = try makeVault()
        let created = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic"), using: .allow)
        assertChanged(try vault.deleteTextCredential(id: created.id, expectedTag: .unloaded, using: .allow),
                      "unloaded tag")
        XCTAssertEqual(try vault.listTextCredentials().map(\.id), [created.id])
        XCTAssertThrowsError(try vault.updateCredentialPermission(
            id: "synthetic-missing", expectedTag: created.rowTag, permission: .hidden, using: .allow)) {
            guard case VaultError.credentialNotFound = $0 else { return XCTFail("expected not found, got \($0)") }
        }
    }

    func testAStaleWriteStillAsksForTheManagementSessionFirst() throws {
        let vault = try makeVault()
        let created = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic"), using: .allow)
        vault.endManagementSession()
        XCTAssertThrowsError(try vault.deleteTextCredential(id: created.id, expectedTag: .unloaded, using: .allow)) {
            guard case VaultError.managementAuthenticationRequired = $0 else {
                return XCTFail("expected the session requirement, got \($0)")
            }
        }
    }
}
