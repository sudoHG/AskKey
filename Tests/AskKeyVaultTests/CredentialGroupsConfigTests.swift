import CryptoKit
import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// The stored group list opens only under its own derived key, so another
/// field's ciphertext never reads as group names, and a legacy row is deleted
/// unread when the App opens the library.
final class CredentialGroupsConfigTests: AgentOrganizationTestSupport {
    private let listValue = #"["synthetic-alpha","synthetic-bravo"]"#
    private let listNotes = #"["synthetic-charlie"]"#

    private func legacyValue(_ plaintext: Data, key: SymmetricKey) throws -> String {
        try VaultCrypto.encrypt(plaintext, using: key).base64EncodedString()
    }

    private func legacyValue(_ names: [String], key: SymmetricKey) throws -> String {
        try legacyValue(JSONEncoder().encode(names), key: key)
    }

    /// A Hidden credential whose value and private notes decode as group lists.
    private func listCredential(_ vault: Vault, store: VaultStore) throws -> CredentialRecord {
        let created = try vault.createTextCredential(.init(name: "Recovery Codes", value: listValue,
            privateNotes: listNotes, permission: .hidden), using: .allow)
        return try XCTUnwrap(store.fetchAllCredentials().first { $0.id == created.id })
    }

    private func reopen(_ harness: Harness) throws -> Vault {
        let vault = Vault(store: harness.store, key: harness.key)
        try vault.beginManagementSession(using: .allow)
        return vault
    }

    private func makeLibrary() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        addTeardownBlock { try? library.close() }
        try library.vault.beginManagementSession(using: .allow)
        return library
    }

    private func assertNoLegacyRowAndOpaqueCurrentRow(_ store: VaultStore, key: SymmetricKey,
                                                      file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNil(try store.configValue(key: CredentialGroupsConfig.legacyKey), file: file, line: line)
        let current = try XCTUnwrap(store.configValue(key: CredentialGroupsConfig.key), file: file, line: line)
        let sealed = try XCTUnwrap(Data(base64Encoded: current), file: file, line: line)
        XCTAssertThrowsError(try VaultCrypto.decryptData(sealed, using: key), file: file, line: line)
    }

    func testStoredGroupsAreNotSealedWithTheVaultKey() throws {
        let harness = try makeHarness { _ in true }
        try harness.vault.createCredentialGroup("Empty", using: .allow)
        try assertNoLegacyRowAndOpaqueCurrentRow(harness.store, key: harness.key)
        XCTAssertEqual(try harness.vault.listCredentialGroups(), ["Empty"])
        XCTAssertEqual(try harness.vault.brokerCredentialGroups(), ["Empty"])
    }

    func testAnotherFieldsCiphertextInTheGroupRowReadsAsNoStoredGroups() throws {
        let harness = try makeHarness { _ in true }
        try credential("Visible", group: "Members", harness: harness)
        let row = try listCredential(harness.vault, store: harness.store)
        for blob in [row.encryptedPayload, row.encryptedPrivateNotes, row.encryptedDisplayName] {
            try harness.vault.createCredentialGroup("Empty", using: .allow)
            try harness.store.setConfigValue(key: CredentialGroupsConfig.key, value: blob.base64EncodedString())
            XCTAssertEqual(try harness.vault.brokerCredentialGroups(), ["Members"])
            XCTAssertEqual(try harness.vault.listCredentialGroups(), ["Members"])
            XCTAssertThrowsError(try harness.vault.requestAgentTextWrite(
                request([.move(credential: "Visible", group: "synthetic-alpha")]))) { error in
                guard case VaultError.credentialUnavailable = error else { return XCTFail("\(error)") }
            }
            // The leaked name freezes like an absent group, not an existing one.
            let creation = request([.createGroup("synthetic-alpha")])
            let ticket = try submitted(harness.vault.requestAgentTextWrite(creation))
            XCTAssertEqual(try harness.vault.frozenAgentOrganizationSummary(operationID: creation.operationID,
                requestID: ticket.requestID, capability: ticket.capability).operations, [.createGroup("synthetic-alpha")])
            XCTAssertEqual(try harness.vault.cancelAgentTextWrite(operationID: creation.operationID,
                requestID: ticket.requestID, capability: ticket.capability), .cancelled)
        }
        try harness.vault.createCredentialGroup("Fresh", using: .allow)
        XCTAssertEqual(try harness.vault.brokerCredentialGroups(), ["Fresh", "Members"])
    }

    func testCorruptedGroupRowReadsAsNoStoredGroupsAndIsReplacedByTheNextWrite() throws {
        for variant in ["not-base64", "truncated", "flipped", "vault-key"] {
            let harness = try makeHarness { _ in true }
            try credential("Visible", group: "Members", harness: harness)
            try harness.vault.createCredentialGroup("Empty", using: .allow)
            let current = try XCTUnwrap(harness.store.configValue(key: CredentialGroupsConfig.key))
            var bytes = try XCTUnwrap(Data(base64Encoded: current))
            bytes[bytes.count - 1] ^= 1
            let value = switch variant {
            case "not-base64": "%%%"
            case "truncated": Data(bytes.prefix(bytes.count - 4)).base64EncodedString()
            case "flipped": bytes.base64EncodedString()
            default: try legacyValue(["Empty", "Planted"], key: harness.key)
            }
            try harness.store.setConfigValue(key: CredentialGroupsConfig.key, value: value)
            XCTAssertEqual(try harness.vault.brokerCredentialGroups(), ["Members"], variant)
            XCTAssertEqual(try harness.vault.listCredentialGroups(), ["Members"], variant)
            try harness.vault.createCredentialGroup("Fresh", using: .allow)
            XCTAssertEqual(try harness.vault.listCredentialGroups(), ["Fresh", "Members"], variant)
            XCTAssertEqual(try harness.vault.brokerCredentialGroups(), ["Fresh", "Members"], variant)
        }
    }

    func testLegacyRowIsDeletedUnreadWhenTheAppOpensTheLibrary() throws {
        let library = try makeLibrary()
        _ = try library.vault.createTextCredential(.init(name: "Member", value: "synthetic-member",
            groupName: "Members"), using: .allow)
        try library.store.setConfigValue(key: CredentialGroupsConfig.legacyKey,
                                         value: legacyValue(["Empty One", "Empty Two"], key: library.key))
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["Members"])
        library.vault.lock()
        try library.reopen()
        try library.vault.beginManagementSession(using: .allow)
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["Members"])
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["Members"])
        XCTAssertNil(try library.store.configValue(key: CredentialGroupsConfig.legacyKey))
        XCTAssertNil(try library.store.configValue(key: CredentialGroupsConfig.key))

        // Next to a current row, the legacy row changes nothing either.
        try library.vault.createCredentialGroup("Empty", using: .allow)
        let current = try library.store.configValue(key: CredentialGroupsConfig.key)
        try library.store.setConfigValue(key: CredentialGroupsConfig.legacyKey,
                                         value: legacyValue(["Planted"], key: library.key))
        library.vault.lock()
        try library.reopen()
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["Empty", "Members"])
        XCTAssertNil(try library.store.configValue(key: CredentialGroupsConfig.legacyKey))
        XCTAssertEqual(try library.store.configValue(key: CredentialGroupsConfig.key), current)
    }

    /// The source row is removed before the next unlock, so its ciphertext is
    /// nowhere else in the library, and restored afterwards with its valid tag.
    func testLegacyRowFromARemovedCredentialsCiphertextNeverYieldsGroups() throws {
        for field in ["value", "notes"] {
            let library = try makeLibrary()
            _ = try library.vault.createTextCredential(.init(name: "Member", value: "synthetic-member",
                groupName: "Members"), using: .allow)
            try library.vault.createCredentialGroup("Empty", using: .allow)
            let row = try listCredential(library.vault, store: library.store)
            let blob = field == "value" ? row.encryptedPayload : row.encryptedPrivateNotes
            try library.store.db.write { db in
                try db.execute(sql: "DELETE FROM credentials WHERE id = ?", arguments: [row.id])
                try db.execute(sql: "DELETE FROM config WHERE key = ?", arguments: [CredentialGroupsConfig.key])
                try db.execute(sql: "INSERT INTO config (key, value) VALUES (?, ?)",
                               arguments: [CredentialGroupsConfig.legacyKey, blob.base64EncodedString()])
            }
            library.vault.lock()
            try library.reopen()
            XCTAssertNil(try library.store.configValue(key: CredentialGroupsConfig.legacyKey), field)
            XCTAssertNil(try library.store.configValue(key: CredentialGroupsConfig.key), field)
            XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["Members"], field)

            try library.store.db.write { try row.insert($0) }
            try library.vault.beginManagementSession(using: .allow)
            XCTAssertEqual(try library.vault.listTextCredentials().map(\.name).sorted(), ["Member", "Recovery Codes"], field)
            XCTAssertEqual(try library.vault.listCredentialGroups(), ["Members"], field)
            XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["Members"], field)
        }
    }

    func testAnyLegacyRowIsDeletedAndTheLibraryOpensNormally() throws {
        let otherKey = VaultCrypto.generateKey()
        let variants: [(String, (SymmetricKey) throws -> String)] = [
            ("group-list", { try self.legacyValue(["Planted"], key: $0) }),
            ("empty-list", { try self.legacyValue([String](), key: $0) }),
            ("not-base64", { _ in "%%%" }),
            ("short", { _ in Data(repeating: 7, count: 20).base64EncodedString() }),
            ("other-key", { _ in try self.legacyValue(["Planted"], key: otherKey) }),
            ("not-a-list", { try self.legacyValue(Data(#"{"name":"Planted"}"#.utf8), key: $0) }),
        ]
        for (variant, value) in variants {
            let harness = try makeHarness { _ in true }
            try credential("Visible", group: "Members", harness: harness)
            try harness.store.setConfigValue(key: CredentialGroupsConfig.legacyKey, value: value(harness.key))
            let vault = try reopen(harness)
            XCTAssertEqual(try vault.listCredentialGroups(), ["Members"], variant)
            XCTAssertEqual(try vault.brokerCredentialGroups(), ["Members"], variant)
            XCTAssertNil(try harness.store.configValue(key: CredentialGroupsConfig.legacyKey), variant)
            XCTAssertNil(try harness.store.configValue(key: CredentialGroupsConfig.key), variant)
        }
    }
}
