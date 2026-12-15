import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// The App passes each write the row tag its view loaded. A stale one saves
/// nothing, reloads the workspace and shows the existing `credentialChanged`
/// copy through the ordinary error alert (credential-sync spec → Permissions).
private let loadedTag = CredentialRowTag(bytes: Data(repeating: 1, count: 33))
private let currentTag = CredentialRowTag(bytes: Data(repeating: 2, count: 33))

@MainActor
final class CredentialVersionBoundWriteViewModelTests: AskKeyAppTestCase {

    private static func credential(_ tag: CredentialRowTag, deleted: Bool = false) -> ManagedTextCredential {
        ManagedTextCredential(
            id: "synthetic-version", name: "Synthetic", value: nil, usageInstructions: "", privateNotes: nil,
            groupName: nil, environmentVariable: nil, permission: .allowed, expiresAt: nil, payloadKind: .text,
            originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil, components: [],
            deletedAt: deleted ? Date(timeIntervalSince1970: 1_800_000_000) : nil, rowTag: tag
        )
    }

    private final class Rows {
        var stored = currentTag
        var passed: [String: CredentialRowTag] = [:]
        var loads = 0

        func write(_ name: String, _ tag: CredentialRowTag) throws {
            passed[name] = tag
            guard tag == stored else { throw VaultError.credentialChanged }
        }
    }

    private func makeModel(_ rows: Rows) -> VaultViewModel {
        var mutations = CredentialWorkspaceMutations.readOnly {
            rows.loads += 1
            return ([Self.credential(rows.stored)], [Self.credential(rows.stored, deleted: true)], [], false)
        }
        mutations.updateCredentialGroup = { _, tag, _ in try rows.write("group", tag) }
        mutations.updateCredentialPermission = { _, tag, _ in try rows.write("permission", tag) }
        mutations.updateCredentialMetadata = { _, tag, _, _, _, _, _ in try rows.write("metadata", tag) }
        mutations.updateText = { _, tag, _ in try rows.write("text", tag) }
        mutations.updateBundle = { _, tag, _ in try rows.write("bundle", tag) }
        mutations.updateFile = { _, tag, _ in try rows.write("file", tag) }
        mutations.deleteText = { _, tag in try rows.write("recycle", tag) }
        mutations.restoreRecycled = { _, tag in try rows.write("restore", tag) }
        let defaults = UserDefaults(suiteName: "CredentialVersionBound-\(UUID().uuidString)")!
        let model = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            accessRecords: .empty,
            eraseLocalLibrary: { _, _, _ in },
            unlockVault: {},
            beginManagementSession: { _ in },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            agentAccessPolicyOperations: AgentAccessPolicyTestState().operations,
            credentialMutations: mutations
        )
        model.hasCompletedOnboarding = true
        model.hasManagementSession = true
        model.isLocked = false
        model.showsLockedWorkbench = false
        return model
    }

    func testEveryWritePassesTheLoadedTagAndAStaleOneShowsTheExistingCopy() {
        let rows = Rows()
        let model = makeModel(rows)
        let stale = Self.credential(loadedTag)
        let staleRecycled = Self.credential(loadedTag, deleted: true)
        let writes: [(String, () -> Void)] = [
            ("group", { model.moveCredential(stale, toGroup: "Synthetic Group") }),
            ("permission", { model.updateCredentialPermission(stale, permission: .hidden) }),
            ("metadata", {
                _ = model.updateCredentialMetadata(id: stale.id, expectedTag: stale.rowTag, name: "Synthetic",
                                                   usageInstructions: "", groupName: nil, permission: .allowed,
                                                   expiresAt: nil)
            }),
            ("text", { model.updateTextCredential(id: stale.id, expectedTag: stale.rowTag,
                                                  .init(name: "Synthetic", value: "synthetic")) }),
            ("bundle", {
                _ = model.updateBundleCredential(id: stale.id, expectedTag: stale.rowTag, .init(
                    name: "Synthetic", components: [.init(name: "API_KEY", value: .text("synthetic"))]))
            }),
            ("file", { model.updateFileCredential(id: stale.id, expectedTag: stale.rowTag, .init(name: "Synthetic")) }),
            ("recycle", { model.deleteTextCredential(stale) }),
            ("restore", { model.restoreRecycledCredential(staleRecycled) }),
        ]
        for (name, write) in writes {
            model.errorMessage = nil
            model.credentials = []
            let loads = rows.loads
            write()
            XCTAssertEqual(rows.passed[name], loadedTag, name)
            XCTAssertEqual(model.errorMessage, UserFacingCopy.message(for: VaultError.credentialChanged), name)
            XCTAssertGreaterThan(rows.loads, loads, "\(name) reloads the workspace")
            XCTAssertEqual(model.credentials.map(\.rowTag), [currentTag], name)
        }

        model.errorMessage = nil
        model.updateCredentialPermission(Self.credential(currentTag), permission: .hidden)
        XCTAssertEqual(rows.passed["permission"], currentTag)
        XCTAssertNil(model.errorMessage)
    }

    func testTheExistingCopyIsTranslated() {
        let key = "The credential changed after this request was created. Submit a new request."
        XCTAssertEqual(AppLanguage.localized(key, language: "en"), key)
        XCTAssertNotEqual(AppLanguage.localized(key, language: "zh-Hans"), key)
    }
}
