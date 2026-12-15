import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// The first-run creation allowance (credential-sync spec → Permissions): an
/// empty library takes its first credential without the management session
/// only on a Mac in no synced library. On a member, creation always needs it.
final class OnboardingMemberCreationTests: XCTestCase {
    private var libraries: [AgentAccessPolicyLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    private func makeLibrary() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        libraries.append(library)
        return library
    }

    private func assertNeedsSession(_ action: @autoclosure () throws -> Void, _ name: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), name, file: file, line: line) {
            guard case VaultError.managementAuthenticationRequired = $0 else {
                return XCTFail("\(name): expected the session requirement, got \($0)", file: file, line: line)
            }
        }
    }

    func testAnEmptyLibraryOnAMacInNoSyncedLibraryKeepsTheFirstRunAllowance() throws {
        let vault = try makeLibrary().vault
        XCTAssertNoThrow(try vault.beginOnboardingCreation())
        XCTAssertFalse(vault.hasActiveManagementSession)
        _ = try vault.createTextCredential(.init(name: "Synthetic First", value: "synthetic"), using: .deny)
        assertNeedsSession(try vault.beginOnboardingCreation(), "second onboarding")
    }

    func testAnEmptyLibraryOnAMemberNeedsTheManagementSession() throws {
        let library = try makeLibrary()
        let vault = library.vault
        try library.store.writeSyncTables { try $0.setState(.binding, Data("synthetic-binding".utf8)) }

        assertNeedsSession(try vault.beginOnboardingCreation(), "onboarding")
        assertNeedsSession(_ = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic"),
                                                              using: .allow), "creation")
        assertNeedsSession(try vault.authorizeBackupImport(), "backup import")
        XCTAssertEqual(try vault.storedCredentialCount(), 0)

        try vault.beginManagementSession(using: .allow)
        _ = try vault.createTextCredential(.init(name: "Synthetic", value: "synthetic"), using: .allow)
        XCTAssertEqual(try vault.listTextCredentials().map(\.name), ["Synthetic"])
    }

    func testABindingThatDoesNotOpenCountsAsOne() throws {
        let library = try makeLibrary()
        let store = try library.store
        try store.writeSyncTables { try $0.setState(.binding, Data("synthetic-binding".utf8)) }
        try store.db.write { try $0.execute(sql: #"UPDATE "sync_state" SET "sealed" = x'00'"#) }

        assertNeedsSession(try library.vault.beginOnboardingCreation(), "onboarding")
        assertNeedsSession(_ = try library.vault.createTextCredential(
            .init(name: "Synthetic", value: "synthetic"), using: .allow), "creation")
    }
}
