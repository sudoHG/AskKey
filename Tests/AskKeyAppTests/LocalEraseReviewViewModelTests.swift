import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// The owner-facing side of an erase journal: the review replaces every
/// other management state, Keep restores the library's Agent access and
/// device services, Erase needs system authentication, and an erase that
/// began is never discarded or continued by Keep.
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
        let review = try await makeReview()
        defer { try? review.library.close() }

        XCTAssertEqual(review.model.settingsEntryState, .eraseReview)
        XCTAssertEqual(review.model.localEraseReviewMode, .unverified)
        XCTAssertNil(review.model.errorMessage)
        XCTAssertFalse(review.model.hasManagementSession)
        XCTAssertTrue(review.model.isAgentAccessPaused)
        XCTAssertNotNil(review.library.keys.appKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: review.journalURL.path))
    }

    func testKeepRemovesTheJournalAndRestartsAgentAccessAndDevices() async throws {
        let review = try await makeReview()
        defer { try? review.library.close() }

        await review.model.keepLibraryAfterUnverifiedErase()

        XCTAssertNotEqual(review.model.settingsEntryState, .eraseReview)
        XCTAssertEqual(review.counts.brokerRetries, 1)
        XCTAssertEqual(review.counts.deviceRestarts, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.journalURL.path))
        XCTAssertFalse(try review.library.vault.isAgentAccessPaused())
        XCTAssertFalse(review.model.isAgentAccessPaused)
        XCTAssertNil(review.model.errorMessage)
    }

    /// The same bar as Settings' erase: the typed word and system authentication.
    func testEraseNeedsTheTypedWordAndSystemAuthenticationThenErases() async throws {
        let allow = Counts()
        let review = try await makeReview(authenticate: { allow.brokerRetries > 0 ? .allow : .deny })
        defer { try? review.library.close() }
        let appKey = review.library.keys.appKey

        let denied = await review.model.confirmUnverifiedLocalErase(confirmation: "ERASE")

        XCTAssertFalse(denied)
        XCTAssertEqual(review.model.localEraseReviewMode, .unverified, "nothing began, so Keep stays")
        XCTAssertEqual(review.library.keys.appKey, appKey)
        XCTAssertNotNil(review.model.errorMessage)
        review.model.errorMessage = nil

        allow.brokerRetries = 1
        for word in ["", "erase", LocalVaultEraseLanguage.simplifiedChinese.confirmationText] {
            let mismatched = await review.model.confirmUnverifiedLocalErase(confirmation: word)
            XCTAssertFalse(mismatched, "erased with \(word.debugDescription)")
            XCTAssertEqual(review.model.localEraseReviewMode, .unverified)
            XCTAssertEqual(review.library.keys.appKey, appKey)
            XCTAssertNotNil(review.model.errorMessage)
            review.model.errorMessage = nil
        }
        XCTAssertFalse(FrozenEraseConfirmationPresentation.accepts(""), "the page keeps Erase disabled without the word")

        let erased = await review.model.confirmUnverifiedLocalErase(confirmation: "ERASE")

        XCTAssertTrue(erased)
        XCTAssertNotEqual(review.model.settingsEntryState, .eraseReview)
        XCTAssertTrue(review.model.isLocked)
        XCTAssertNil(review.library.keys.appKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.journalURL.path))
        XCTAssertEqual(review.counts.brokerRetries, 1)
    }

    /// An erase confirmed here that stops partway leaves a sealed journal.
    /// Keep then neither discards it nor lets Agent access resume, which
    /// would complete the erase; only erasing again is offered.
    func testKeepAfterAnEraseStoppedPartwayNeitherDiscardsNorContinuesIt() async throws {
        let review = try await makeReview(failingSave: .deliveriesCleared)
        defer { try? review.library.close() }
        let appKey = review.library.keys.appKey

        let erased = await review.model.confirmUnverifiedLocalErase(confirmation: "ERASE")

        XCTAssertFalse(erased)
        XCTAssertNotNil(review.model.errorMessage)
        XCTAssertEqual(review.model.localEraseReviewMode, .unfinished)
        XCTAssertTrue(review.library.vault.hasUnfinishedLocalErase())

        // Also when Keep was pressed on the page before it changed.
        review.model.localEraseReviewMode = .unverified
        await review.model.keepLibraryAfterUnverifiedErase()

        XCTAssertEqual(review.model.localEraseReviewMode, .unfinished)
        XCTAssertEqual(review.counts.brokerRetries, 0, "Agent access must not start and complete the erase")
        XCTAssertEqual(review.counts.deviceRestarts, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: review.journalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: review.library.directory.appendingPathComponent("library/credentials-v2.db").path))
        XCTAssertEqual(review.library.keys.appKey, appKey)

        // The owner already typed the word for this erase; continuing needs authentication only.
        review.counts.failingSave = nil
        let retried = await review.model.retryUnfinishedLocalErase()

        XCTAssertTrue(retried)
        XCTAssertNil(review.model.localEraseReviewMode)
        XCTAssertNil(review.library.keys.appKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.journalURL.path))
    }

    func testLaunchRecoversBeforeBindingAndRoutesAnUnverifiedJournalToTheReview() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try AskKeyAppSource.read(from: root)
        let start = try XCTUnwrap(app.range(of: "private func startBroker()"))
        let launch = String(app[start.lowerBound...])
        let recover = try XCTUnwrap(launch.range(of: "try Vault.shared.recoverInterruptedLocalErase()"))
        let staging = try XCTUnwrap(launch.range(of: "fileWrites = try BrokerFileWriteCoordinator("))
        let listen = try XCTUnwrap(launch.range(of: "try server.start()"))
        XCTAssertLessThan(recover.lowerBound, staging.lowerBound, "recovery can delete the staging folder")
        XCTAssertLessThan(recover.lowerBound, listen.lowerBound, "recovery can delete the socket")
        let recoveryFailure = String(launch[recover.upperBound..<staging.lowerBound])
        XCTAssertTrue(recoveryFailure.contains("vault.presentUnverifiedLocalErase()"))
        XCTAssertTrue(recoveryFailure.contains("return"))

        let prepare = try XCTUnwrap(launch.range(of: "try Vault.shared.prepareAgentRuntime()"))
        let failure = String(launch[prepare.upperBound...])
        let stop = try XCTUnwrap(failure.range(of: "server.stop()"))
        let review = try XCTUnwrap(failure.range(of: "vault.presentUnverifiedLocalErase()"))
        let serving = try XCTUnwrap(failure.range(of: "brokerServer = server"))
        XCTAssertLessThan(stop.lowerBound, review.lowerBound)
        XCTAssertLessThan(review.lowerBound, serving.lowerBound)
    }

    // MARK: Support

    private struct Review {
        let library: AgentAccessPolicyTestLibrary
        let model: VaultViewModel
        let counts: Counts
        var journalURL: URL { library.vault.localEraseJournalURL }
    }

    /// An unverified journal found at management unlock. `failingSave`
    /// stops the erase confirmed on the page before it saves that checkpoint.
    private func makeReview(
        authenticate: @escaping () -> ManagementAuthenticator = { .allow },
        failingSave: LocalVaultEraseState? = nil
    ) async throws -> Review {
        let library = try AgentAccessPolicyTestLibrary()
        let counts = Counts()
        counts.failingSave = failingSave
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
        let journalURL = library.vault.localEraseJournalURL
        model.localEraseOperations = .init(
            confirm: { word, language, authenticator in
                let journal = StoppingJournal(url: journalURL, counts: counts)
                try library.vault.makeLocalEraseCoordinator(journal: journal)
                    .confirmUnverifiedErase(confirmation: word, language: language, using: authenticator)
            },
            retryUnfinished: { authenticator in
                let journal = StoppingJournal(url: journalURL, counts: counts)
                try library.vault.makeLocalEraseCoordinator(journal: journal).retryUnfinishedErase(using: authenticator)
            },
            discard: { try library.vault.discardUnverifiedLocalErase() },
            hasUnfinishedErase: { library.vault.hasUnfinishedLocalErase() },
            resumeDeviceServices: { counts.deviceRestarts += 1 }
        )
        model.retryBrokerStart = { counts.brokerRetries += 1 }
        try FileLocalVaultEraseJournalStore(url: journalURL)
            .save(LocalVaultEraseJournalRecord(unauthenticated: .confirmed))
        model.isLocked = true
        await model.unlockForManagement()
        return Review(library: library, model: model, counts: counts)
    }
}

private final class Counts: @unchecked Sendable {
    var brokerRetries = 0
    var deviceRestarts = 0
    var failingSave: LocalVaultEraseState?
}

/// The real journal file, failing to save one checkpoint as a process
/// stopped right after the step before it would.
private final class StoppingJournal: LocalVaultEraseJournalStore {
    private let file: FileLocalVaultEraseJournalStore
    private let counts: Counts

    init(url: URL, counts: Counts) {
        file = FileLocalVaultEraseJournalStore(url: url)
        self.counts = counts
    }

    func load() throws -> LocalVaultEraseJournalRecord? { try file.load() }
    func save(_ record: LocalVaultEraseJournalRecord) throws {
        if record.state == counts.failingSave { throw CocoaError(.fileWriteUnknown) }
        try file.save(record)
    }
    func clear() throws { try file.clear() }
}
