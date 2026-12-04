import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// The owner-facing side of an erase journal the App could not verify: the
/// review replaces every other management state, Keep restores the library's
/// Agent access, and Erase needs system authentication.
@MainActor
final class LocalEraseReviewViewModelTests: AskKeyAppTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AskKey.erase-review.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set("en", forKey: "languageMode")
        defaults.set(true, forKey: "hasCompletedOnboarding")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testUnverifiedJournalShowsTheReviewInsteadOfManagement() async throws {
        let (library, model, _) = try await makeReview()
        defer { try? library.close() }

        XCTAssertEqual(model.settingsEntryState, .eraseReview)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.hasManagementSession)
        XCTAssertTrue(model.isAgentAccessPaused)
        XCTAssertNotNil(library.keys.appKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))
    }

    func testKeepRemovesTheJournalAndRestartsAgentAccess() async throws {
        let (library, model, retries) = try await makeReview()
        defer { try? library.close() }

        model.keepLibraryAfterUnverifiedErase()

        XCTAssertNotEqual(model.settingsEntryState, .eraseReview)
        XCTAssertEqual(retries.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))
        XCTAssertFalse(try library.vault.isAgentAccessPaused())
        XCTAssertFalse(model.isAgentAccessPaused)
        XCTAssertNil(model.errorMessage)
    }

    func testEraseNeedsSystemAuthenticationThenErases() async throws {
        let allow = RetryCounter()
        let (library, model, retries) = try await makeReview(authenticate: { allow.count > 0 ? .allow : .deny })
        defer { try? library.close() }
        let appKey = library.keys.appKey

        let denied = await model.confirmUnverifiedLocalErase()

        XCTAssertFalse(denied)
        XCTAssertEqual(model.settingsEntryState, .eraseReview)
        XCTAssertEqual(library.keys.appKey, appKey)
        XCTAssertNotNil(model.errorMessage)
        model.errorMessage = nil

        allow.count = 1
        let erased = await model.confirmUnverifiedLocalErase()

        XCTAssertTrue(erased)
        XCTAssertNotEqual(model.settingsEntryState, .eraseReview)
        XCTAssertTrue(model.isLocked)
        XCTAssertNil(library.keys.appKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))
        XCTAssertEqual(retries.count, 1)
    }

    func testLaunchRoutesAnUnverifiedJournalToTheReview() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try AskKeyAppSource.read(from: root)
        let start = try XCTUnwrap(app.range(of: "private func startBroker()"))
        let launch = String(app[start.lowerBound...])
        let prepare = try XCTUnwrap(launch.range(of: "try Vault.shared.prepareAgentRuntime()"))
        let failure = String(launch[prepare.upperBound...])
        let stop = try XCTUnwrap(failure.range(of: "server.stop()"))
        let review = try XCTUnwrap(failure.range(of: "vault.presentUnverifiedLocalErase()"))
        let serving = try XCTUnwrap(failure.range(of: "brokerServer = server"))
        XCTAssertLessThan(stop.lowerBound, review.lowerBound)
        XCTAssertLessThan(review.lowerBound, serving.lowerBound)
    }

    // MARK: Support

    private func makeReview(
        authenticate: @escaping () -> ManagementAuthenticator = { .allow }
    ) async throws -> (AgentAccessPolicyTestLibrary, VaultViewModel, RetryCounter) {
        let library = try AgentAccessPolicyTestLibrary()
        let retries = RetryCounter()
        let model = VaultViewModel(
            runtimeFileCleanupFailures: { false },
            accessRecords: .empty,
            eraseLocalLibrary: { _, _, _ in XCTFail("The review never uses Settings' erase") },
            authenticateLocalErase: { reason in
                XCTAssertEqual(reason, "Erase the local Ask Key vault")
                return authenticate()
            },
            unlockVault: { try library.vault.unlock() },
            beginManagementSession: { try library.vault.beginManagementSession(using: $0) },
            authenticateDeviceOwner: { _ in .authenticated(.allow) },
            preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            agentAccessPolicyOperations: library.operations,
            credentialMutations: .readOnly { ([], [], [], false) }
        )
        model.localEraseReview = .init(
            confirm: { try library.vault.confirmUnverifiedLocalErase(using: $0) },
            discard: { try library.vault.discardUnverifiedLocalErase() }
        )
        model.retryBrokerStart = { retries.count += 1 }
        try FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
            .save(LocalVaultEraseJournalRecord(unauthenticated: .confirmed))
        model.isLocked = true
        await model.unlockForManagement()
        return (library, model, retries)
    }
}

private final class RetryCounter: @unchecked Sendable {
    var count = 0
}
