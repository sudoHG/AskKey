import CryptoKit
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// Only the App can authorize a local erase: a journal another process wrote
/// never deletes the library or its keys, and no launch serves Agent requests
/// before erase recovery has run or while an unverified journal is left.
final class LocalEraseJournalTrustTests: XCTestCase {
    private var libraries: [AgentAccessPolicyLibrary] = []
    private var relaunched: [Vault] = []

    override func tearDown() {
        for vault in relaunched { try? vault.store.close() }
        for library in libraries { try? library.close() }
        relaunched = []
        libraries = []
        super.tearDown()
    }

    private static let destructiveStates: [LocalVaultEraseState] = [
        .confirmed, .operationsQuiesced, .deliveriesCleared, .backupsStopped, .dataDeleted,
    ]

    func testForgedJournalInEveryStateKeepsDataAndKeyAndRefusesAgents() throws {
        for state in Self.destructiveStates {
            for (label, forged) in forgeries(of: state) {
                let library = try makeLibrary()
                let appKey = try XCTUnwrap(library.keys.appKey)
                let journal = FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
                try journal.save(forged)

                XCTAssertThrowsError(try library.vault.unlock(), "\(state) \(label)") {
                    XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal)
                }
                assertIntact(library, appKey: appKey, "\(state) \(label) on unlock")
                XCTAssertTrue(try library.vault.isAgentAccessPaused(), "\(state) \(label)")
                XCTAssertThrowsError(try library.vault.brokerCredentialCatalog(cancellation: .init()))

                let launch = try relaunch(library)
                XCTAssertThrowsError(try launch.prepareAgentRuntime(), "\(state) \(label)") {
                    XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal)
                }
                XCTAssertThrowsError(try launch.brokerCredentialCatalog(cancellation: .init()),
                                     "a launch with \(state) \(label) must not serve")
                assertIntact(library, appKey: appKey, "\(state) \(label) on launch")
                XCTAssertEqual(try journal.load(), forged)
            }
        }
    }

    func testKeepingTheLibraryDiscardsTheJournalAndServesAgain() throws {
        let library = try makeLibrary()
        let journal = FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
        try journal.save(LocalVaultEraseJournalRecord(unauthenticated: .confirmed))
        let launch = try relaunch(library)
        XCTAssertThrowsError(try launch.prepareAgentRuntime())

        try launch.discardUnverifiedLocalErase()

        XCTAssertNil(try journal.load())
        try launch.prepareAgentRuntime()
        XCTAssertEqual(try launch.brokerCredentialCatalog(cancellation: .init()).count, 1)
    }

    func testJournalWrittenWhileServingStopsAgentsAtTheNextUnlock() throws {
        let library = try makeLibrary()
        XCTAssertEqual(try library.vault.brokerCredentialCatalog(cancellation: .init()).count, 1)
        let delivery = try library.manager.materialize(credentialID: "synthetic", bytes: Data("synthetic".utf8))
        let journal = FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
        try journal.save(LocalVaultEraseJournalRecord(unauthenticated: .deliveriesCleared))

        XCTAssertThrowsError(try library.vault.unlock())

        XCTAssertThrowsError(try library.vault.brokerCredentialCatalog(cancellation: .init()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivery.url.path))
        try library.vault.discardUnverifiedLocalErase()
        try library.vault.unlock()
        XCTAssertEqual(try library.vault.brokerCredentialCatalog(cancellation: .init()).count, 1)
    }

    func testConfirmingAnUnverifiedEraseNeedsSystemAuthentication() throws {
        let library = try makeLibrary()
        let appKey = try XCTUnwrap(library.keys.appKey)
        try FileLocalVaultEraseJournalStore(url: library.vault.localEraseJournalURL)
            .save(LocalVaultEraseJournalRecord(unauthenticated: .operationsQuiesced))
        XCTAssertThrowsError(try library.vault.unlock())
        library.vault.endManagementSession()

        XCTAssertThrowsError(try library.vault.confirmUnverifiedLocalErase(using: .deny)) {
            XCTAssertEqual($0 as? LocalVaultEraseError, .authenticationRequired)
        }
        assertIntact(library, appKey: appKey, "denied confirmation")

        try library.vault.confirmUnverifiedLocalErase(using: .allow)

        XCTAssertFalse(FileManager.default.fileExists(atPath: library.paths.directory.path))
        XCTAssertNil(library.keys.appKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))
    }

    func testGenuineEraseInterruptedAfterEachStepCompletesOnTheNextLaunch() throws {
        for checkpoint in [LocalVaultEraseState.operationsQuiesced, .deliveriesCleared, .dataDeleted, .keyDeleted] {
            let library = try makeLibrary()
            let appKey = try XCTUnwrap(library.keys.appKey)
            let journal = InterruptedJournal(url: library.vault.localEraseJournalURL, failingSave: checkpoint)
            XCTAssertThrowsError(try library.vault.makeLocalEraseCoordinator(journal: journal)
                .erase(confirmation: "ERASE", language: .english, using: .allow))
            XCTAssertTrue(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))

            // The next launch, in the background, completes the erase before it serves.
            let launch = try relaunch(library)
            try launch.prepareAgentRuntime()

            XCTAssertFalse(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path),
                           "journal left after an erase interrupted before \(checkpoint)")
            XCTAssertNotEqual(library.keys.appKey, appKey, "old key left after \(checkpoint)")
            XCTAssertEqual(try launch.brokerCredentialCatalog(cancellation: .init()).count, 0,
                           "old credentials served after \(checkpoint)")
        }
    }

    func testManagementUnlockAlsoCompletesAGenuineInterruptedErase() throws {
        let library = try makeLibrary()
        let appKey = try XCTUnwrap(library.keys.appKey)
        let journal = InterruptedJournal(url: library.vault.localEraseJournalURL, failingSave: .deliveriesCleared)
        XCTAssertThrowsError(try library.vault.makeLocalEraseCoordinator(journal: journal)
            .erase(confirmation: "ERASE", language: .english, using: .allow))
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.paths.currentDatabase.path))

        try library.vault.unlock()

        XCTAssertNotEqual(library.keys.appKey, appKey)

        XCTAssertFalse(FileManager.default.fileExists(atPath: library.vault.localEraseJournalURL.path))
        XCTAssertTrue(try library.vault.store.fetchAllCredentials().isEmpty)
    }

    // MARK: Support

    private func makeLibrary() throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary()
        libraries.append(library)
        _ = try library.vault.createTextCredential(.init(
            name: "SYNTHETIC_TOKEN", value: "synthetic-erase-value",
            environmentVariable: "SYNTHETIC_TOKEN", permission: .allowed
        ), using: .deny)
        return library
    }

    /// A second process on the same library and keys, as a later launch is.
    private func relaunch(_ library: AgentAccessPolicyLibrary) throws -> Vault {
        let deliveries = library.root.appendingPathComponent("deliveries-\(relaunched.count)")
        let vault = Vault(paths: library.paths, keyStore: library.keys,
                          fileDeliveryManager: try FileDeliveryManager(rootURL: deliveries))
        relaunched.append(vault)
        return vault
    }

    private func forgeries(of state: LocalVaultEraseState) -> [(String, LocalVaultEraseJournalRecord)] {
        let nonce = LocalVaultEraseJournalAuthentication.newNonce()
        return [
            ("written by 0.7.x", LocalVaultEraseJournalRecord(unauthenticated: state)),
            ("sealed with another key",
             LocalVaultEraseJournalAuthentication.seal(state, nonce: nonce, using: SymmetricKey(size: .bits256))),
            ("with a made-up tag", LocalVaultEraseJournalRecord(state: state, nonce: nonce, tag: Data(repeating: 7, count: 32))),
        ]
    }

    private func assertIntact(_ library: AgentAccessPolicyLibrary, appKey: Data, _ message: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.paths.currentDatabase.path), message, file: file, line: line)
        XCTAssertEqual(library.keys.appKey, appKey, message, file: file, line: line)
        XCTAssertNotNil(library.keys.policy, message, file: file, line: line)
    }
}

/// Writes the real journal file but fails saving one checkpoint once, as a
/// process killed right after the step before it would.
private final class InterruptedJournal: LocalVaultEraseJournalStore {
    private let file: FileLocalVaultEraseJournalStore
    private var failingSave: LocalVaultEraseState?

    init(url: URL, failingSave: LocalVaultEraseState) {
        file = FileLocalVaultEraseJournalStore(url: url)
        self.failingSave = failingSave
    }

    func load() throws -> LocalVaultEraseJournalRecord? { try file.load() }
    func save(_ record: LocalVaultEraseJournalRecord) throws {
        if record.state == failingSave {
            failingSave = nil
            throw SyntheticPolicyFailure()
        }
        try file.save(record)
    }
    func clear() throws { try file.clear() }
}
