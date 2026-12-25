import XCTest
import CryptoKit
import AskKeyBroker
import AskKeyDevices
import os
@testable import AskKeyVault

final class LocalVaultLifecycleTests: XCTestCase {
    func testEraseConfirmationMatchesTheFrozenChineseWorkspace() {
        XCTAssertEqual(LocalVaultEraseLanguage.simplifiedChinese.confirmationText, "抹除")
    }

    func testEnglishEraseConfirmationRunsTheRealCoordinator() throws {
        let harness = LifecycleHarness()

        try harness.coordinator.erase(
            confirmation: "ERASE",
            language: .english,
            using: .allow
        )

        XCTAssertEqual(
            harness.actions,
            [.quiesceOperations, .cleanupDeliveries, .deleteData, .deleteKey]
        )
    }

    func testEraseRejectsTheOtherLanguagesConfirmationWord() {
        for (confirmation, language) in [
            ("抹除", LocalVaultEraseLanguage.english),
            ("ERASE", LocalVaultEraseLanguage.simplifiedChinese),
        ] {
            let harness = LifecycleHarness()
            XCTAssertThrowsError(
                try harness.coordinator.erase(
                    confirmation: confirmation,
                    language: language,
                    using: .allow
                )
            ) { error in
                XCTAssertEqual(error as? LocalVaultEraseError, .confirmationMismatch)
            }
            XCTAssertTrue(harness.actions.isEmpty)
        }
    }

    func testEraseRequiresDeviceAuthenticationAndExactConfirmation() throws {
        let harness = LifecycleHarness()

        XCTAssertThrowsError(
            try harness.coordinator.erase(
                confirmation: LocalVaultEraseLanguage.simplifiedChinese.confirmationText,
                language: .simplifiedChinese,
                using: .deny
            )
        ) { error in
            XCTAssertEqual(error as? LocalVaultEraseError, .authenticationRequired)
        }
        XCTAssertThrowsError(
            try harness.coordinator.erase(
                confirmation: "erase ask key",
                language: .simplifiedChinese,
                using: .allow
            )
        ) { error in
            XCTAssertEqual(error as? LocalVaultEraseError, .confirmationMismatch)
        }

        XCTAssertNil(try harness.journal.load())
        XCTAssertTrue(harness.actions.isEmpty)
    }

    func testEraseQuiescesEverythingAndDeletesLocalKeyLast() throws {
        let harness = LifecycleHarness()

        try harness.coordinator.erase(
            confirmation: LocalVaultEraseLanguage.simplifiedChinese.confirmationText,
            language: .simplifiedChinese,
            using: .allow
        )

        XCTAssertEqual(
            harness.actions,
            [.quiesceOperations, .cleanupDeliveries, .deleteData, .deleteKey]
        )
        XCTAssertNil(try harness.journal.load())
    }

    func testEveryEraseCrashPointRecoversForwardWithoutDeletingKeyEarly() throws {
        for crashAction in LifecycleAction.allCases {
            let harness = LifecycleHarness(crashAfter: crashAction)

            XCTAssertThrowsError(
                try harness.coordinator.erase(
                    confirmation: LocalVaultEraseLanguage.simplifiedChinese.confirmationText,
                    language: .simplifiedChinese,
                    using: .allow
                )
            )
            XCTAssertNotNil(try harness.journal.load(), "missing journal after \(crashAction)")

            try harness.coordinator.recoverIfNeeded()

            XCTAssertNil(try harness.journal.load(), "journal survived recovery after \(crashAction)")
            let dataIndex = try XCTUnwrap(harness.actions.lastIndex(of: .deleteData))
            let keyIndex = try XCTUnwrap(harness.actions.lastIndex(of: .deleteKey))
            XCTAssertLessThan(dataIndex, keyIndex, "key was deleted before data after \(crashAction)")
            XCTAssertEqual(harness.actions.last, .deleteKey)
        }
    }

    func testEraseInterruptedBeforeEachCheckpointRecoversForward() throws {
        for checkpoint in [LocalVaultEraseState.operationsQuiesced, .deliveriesCleared, .dataDeleted, .keyDeleted] {
            let harness = LifecycleHarness()
            harness.journal.failingSave = checkpoint
            XCTAssertThrowsError(try harness.coordinator.erase(confirmation: "ERASE", language: .english, using: .allow))
            XCTAssertNotNil(try harness.journal.load(), "missing journal before \(checkpoint)")

            try harness.coordinator.recoverIfNeeded()

            XCTAssertNil(try harness.journal.load(), "journal survived recovery before \(checkpoint)")
            XCTAssertNil(harness.appKey, "the key survived recovery before \(checkpoint)")
            XCTAssertEqual(harness.actions.last, .deleteKey)
            XCTAssertEqual(harness.actions.filter { $0 == .deleteKey }.count, 1, "before \(checkpoint)")
        }
    }

    func testSealedJournalRecoversWithoutRepeatingAuthenticationOrConfirmation() throws {
        for checkpoint in [LocalVaultEraseState.deliveriesCleared, .backupsStopped] {
            let resumed = LifecycleHarness()
            try resumed.journal.save(resumed.sealed(checkpoint))
            try resumed.coordinator.recoverIfNeeded()
            XCTAssertEqual(resumed.actions, [.deleteData, .deleteKey])
            XCTAssertNil(try resumed.journal.load())
        }
    }

    func testEveryCheckpointTheEraseWritesIsSealedWithOneNonce() throws {
        let harness = LifecycleHarness()
        try harness.coordinator.erase(confirmation: "ERASE", language: .english, using: .allow)
        XCTAssertEqual(harness.journal.saved.map(\.state),
                       [.confirmed, .operationsQuiesced, .deliveriesCleared, .dataDeleted, .keyDeleted])
        for record in harness.journal.saved {
            XCTAssertTrue(LocalVaultEraseJournalAuthentication.verifies(record, using: harness.key))
            XCTAssertFalse(LocalVaultEraseJournalAuthentication.verifies(record, using: SymmetricKey(size: .bits256)))
        }
        XCTAssertEqual(Set(harness.journal.saved.compactMap(\.nonce)).count, 1)
        let next = LifecycleHarness(key: harness.key)
        try next.coordinator.erase(confirmation: "ERASE", language: .english, using: .allow)
        XCTAssertNotEqual(next.journal.saved.first?.nonce, harness.journal.saved.first?.nonce)
    }

    func testForgedJournalInEveryDestructiveStateDeletesNothing() throws {
        let otherKey = SymmetricKey(size: .bits256)
        let destructive: [LocalVaultEraseState] = [.confirmed, .operationsQuiesced, .deliveriesCleared, .backupsStopped, .dataDeleted]
        for state in destructive {
            let nonce = LocalVaultEraseJournalAuthentication.newNonce()
            let sealed = LocalVaultEraseJournalAuthentication.seal(state, nonce: nonce, using: otherKey)
            let forgeries: [(String, LocalVaultEraseJournalRecord)] = [
                ("0.7.x bare state", LocalVaultEraseJournalRecord(unauthenticated: state)),
                ("another key", sealed),
                ("missing tag", LocalVaultEraseJournalRecord(state: state, nonce: nonce, tag: nil)),
                ("short nonce", LocalVaultEraseJournalRecord(state: state, nonce: Data(nonce.prefix(16)), tag: sealed.tag)),
            ]
            for (label, forged) in forgeries {
                let harness = LifecycleHarness()
                try harness.journal.save(forged)
                XCTAssertThrowsError(try harness.coordinator.recoverIfNeeded(), "\(state) \(label)") {
                    XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal)
                }
                XCTAssertTrue(harness.actions.isEmpty, "\(state) \(label) ran \(harness.actions)")
                XCTAssertEqual(try harness.journal.load(), forged, "\(state) \(label) changed the journal")
            }
        }
    }

    func testCheckpointMovedFromAnotherStateIsRefused() throws {
        let harness = LifecycleHarness()
        let quiesced = harness.sealed(.operationsQuiesced)
        try harness.journal.save(LocalVaultEraseJournalRecord(state: .dataDeleted, nonce: quiesced.nonce, tag: quiesced.tag))
        XCTAssertThrowsError(try harness.coordinator.recoverIfNeeded())
        XCTAssertTrue(harness.actions.isEmpty)
    }

    func testJournalThatCanOnlyClearItselfIsClearedWithoutAnyAction() throws {
        for record in [LocalVaultEraseJournalRecord(unauthenticated: .keyDeleted),
                       LifecycleHarness().sealed(.keyDeleted)] {
            let harness = LifecycleHarness()
            try harness.journal.save(record)
            try harness.coordinator.recoverIfNeeded()
            XCTAssertTrue(harness.actions.isEmpty)
            XCTAssertNil(try harness.journal.load())
        }
        // Without an App key, a data-deleted checkpoint has only the journal left.
        let keyGone = LifecycleHarness()
        try keyGone.journal.save(keyGone.sealed(.dataDeleted))
        keyGone.appKey = nil
        try keyGone.coordinator.recoverIfNeeded()
        XCTAssertTrue(keyGone.actions.isEmpty)
        XCTAssertNil(try keyGone.journal.load())
    }

    func testWithoutAnAppKeyEarlierCheckpointsAreUnverified() throws {
        for state in [LocalVaultEraseState.confirmed, .operationsQuiesced, .deliveriesCleared, .backupsStopped] {
            let harness = LifecycleHarness()
            try harness.journal.save(harness.sealed(state))
            harness.appKey = nil
            XCTAssertThrowsError(try harness.coordinator.recoverIfNeeded()) {
                XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal)
            }
            XCTAssertTrue(harness.actions.isEmpty)
            XCTAssertNotNil(try harness.journal.load())
        }
    }

    func testUnreadableAppKeyStopsRecoveryWithoutDeletingOrClearing() throws {
        let harness = LifecycleHarness()
        try harness.journal.save(harness.sealed(.deliveriesCleared))
        harness.appKeyFailure = LifecycleTestError.injected
        XCTAssertThrowsError(try harness.coordinator.recoverIfNeeded()) {
            XCTAssertEqual($0 as? LifecycleTestError, .injected)
        }
        XCTAssertThrowsError(try harness.coordinator.discardUnverifiedJournal())
        XCTAssertTrue(harness.actions.isEmpty)
        XCTAssertNotNil(try harness.journal.load())
    }

    func testDiscardRemovesOnlyAnUnverifiedJournal() throws {
        let forged = LifecycleHarness()
        try forged.journal.save(LocalVaultEraseJournalRecord(unauthenticated: .confirmed))
        try forged.coordinator.discardUnverifiedJournal()
        XCTAssertNil(try forged.journal.load())
        XCTAssertTrue(forged.actions.isEmpty)

        XCTAssertFalse(forged.coordinator.hasSealedJournal())

        // An erase that began is neither discarded nor continued.
        let sealed = LifecycleHarness()
        try sealed.journal.save(sealed.sealed(.deliveriesCleared))
        XCTAssertTrue(sealed.coordinator.hasSealedJournal())
        XCTAssertThrowsError(try sealed.coordinator.discardUnverifiedJournal()) {
            XCTAssertEqual($0 as? LocalVaultEraseError, .eraseUnfinished)
        }
        XCTAssertNotNil(try sealed.journal.load())
        XCTAssertTrue(sealed.actions.isEmpty)
        sealed.appKeyFailure = LifecycleTestError.injected
        XCTAssertFalse(sealed.coordinator.hasSealedJournal(), "unknown is not reported as sealed")
    }

    func testConfirmingAnUnverifiedEraseNeedsAuthenticationAndTheTypedWordLikeSettings() throws {
        let harness = LifecycleHarness()
        try harness.journal.save(LocalVaultEraseJournalRecord(unauthenticated: .dataDeleted))
        XCTAssertThrowsError(try harness.coordinator.confirmUnverifiedErase(
            confirmation: "ERASE", language: .english, using: .deny)) {
            XCTAssertEqual($0 as? LocalVaultEraseError, .authenticationRequired)
        }
        for (word, language) in [("", LocalVaultEraseLanguage.english), ("erase", .english),
                                 ("ERASE", .simplifiedChinese)] {
            XCTAssertThrowsError(try harness.coordinator.confirmUnverifiedErase(
                confirmation: word, language: language, using: .allow)) {
                XCTAssertEqual($0 as? LocalVaultEraseError, .confirmationMismatch)
            }
        }
        XCTAssertTrue(harness.actions.isEmpty)
        XCTAssertEqual(try harness.journal.load(), LocalVaultEraseJournalRecord(unauthenticated: .dataDeleted))
        try harness.coordinator.confirmUnverifiedErase(confirmation: "ERASE", language: .english, using: .allow)
        XCTAssertEqual(harness.actions, [.quiesceOperations, .cleanupDeliveries, .deleteData, .deleteKey])
        XCTAssertNil(try harness.journal.load())

        let none = LifecycleHarness()
        try none.coordinator.confirmUnverifiedErase(confirmation: "ERASE", language: .english, using: .allow)
        XCTAssertTrue(none.actions.isEmpty, "no journal, nothing to confirm")
    }

    func testRetryingAnUnfinishedEraseNeedsAuthenticationAndContinuesOnlyASealedJournal() throws {
        let sealed = LifecycleHarness()
        try sealed.journal.save(sealed.sealed(.deliveriesCleared))
        XCTAssertThrowsError(try sealed.coordinator.retryUnfinishedErase(using: .deny)) {
            XCTAssertEqual($0 as? LocalVaultEraseError, .authenticationRequired)
        }
        XCTAssertTrue(sealed.actions.isEmpty)
        try sealed.coordinator.retryUnfinishedErase(using: .allow)
        XCTAssertEqual(sealed.actions, [.deleteData, .deleteKey])
        XCTAssertNil(try sealed.journal.load())

        // A journal swapped for one the App did not seal needs the typed word again.
        let forged = LifecycleHarness()
        try forged.journal.save(LocalVaultEraseJournalRecord(unauthenticated: .confirmed))
        XCTAssertThrowsError(try forged.coordinator.retryUnfinishedErase(using: .allow)) {
            XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal)
        }
        XCTAssertTrue(forged.actions.isEmpty)
    }

    func testFileJournalReadsTheSealedAndThe07Formats() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyEraseJournal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("erase.journal")
        let store = FileLocalVaultEraseJournalStore(url: url)
        XCTAssertNil(try store.load())
        let sealed = LifecycleHarness().sealed(.operationsQuiesced)
        try store.save(sealed)
        XCTAssertEqual(try store.load(), sealed)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber, 0o600)
        try Data("\"deliveriesCleared\"".utf8).write(to: url)
        XCTAssertEqual(try store.load(), LocalVaultEraseJournalRecord(unauthenticated: .deliveriesCleared))
        try store.clear()
        XCTAssertNil(try store.load())
        try store.clear()
    }

    func testFileJournalRefusesMalformedLinkedAndOversizedEntries() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyEraseJournal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("erase.journal")
        let store = FileLocalVaultEraseJournalStore(url: url)
        for bytes in [Data("not json".utf8), Data("\"eraseEverything\"".utf8),
                      Data(#"{"version":2,"state":"confirmed","nonce":"","tag":""}"#.utf8),
                      Data(repeating: 0x20, count: 5000)] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal) }
        }
        try FileManager.default.removeItem(at: url)
        let target = directory.appendingPathComponent("target")
        try Data("\"confirmed\"".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try store.load()) { XCTAssertEqual($0 as? LocalVaultEraseError, .unverifiedJournal) }
        try store.clear()
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "clear removes the link, not its target")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.clear())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testEraseDeletesTheSyncTablesWithTheLibraryAndBothSyncKeychainValues() async throws {
        let library = try AgentAccessPolicyLibrary()
        defer { try? library.close() }
        try library.vault.beginManagementSession(using: .allow)
        try library.store.writeSyncTables { try $0.setState(.binding, Data("synthetic-binding".utf8)) }
        try library.vault.saveSyncAllowRemote(true, libraryID: .random())
        try library.vault.saveSyncWriterMark(.init(deviceID: try XCTUnwrap(DeviceID(rawValue: Data(count: 16))), mark: 1))
        XCTAssertNotNil(library.keys.deviceItems[.syncWriterMark])

        try await library.vault.eraseLocalLibrary(confirmation: "ERASE", language: .english, using: .allow)

        XCTAssertFalse(FileManager.default.fileExists(atPath: library.paths.directory.path))
        XCTAssertNil(library.keys.deviceItems[.syncWriterMark])
        XCTAssertNil(library.keys.deviceItems[.syncAllowRemote])
        XCTAssertNil(library.keys.appKey)
    }

    /// What an erase waits for comes after everything that can refuse it and before its first step. From there on it goes on,
    /// also once the management session has ended. Going on with an interrupted one waits for nothing.
    @MainActor
    func testTheFarewellComesBetweenTheConfirmationAndTheFirstStep() async throws {
        let library = try AgentAccessPolicyLibrary(), vault = library.vault
        defer { try? library.close() }
        let steps = OSAllocatedUnfairLock(initialState: [String]())
        try vault.beginManagementSession(using: .allow)
        vault.setDeviceServicesStopHandler { steps.withLock { $0.append("stop") } }
        vault.setLocalEraseFarewell { _ in
            steps.withLock { $0.append("farewell") }
            XCTAssertFalse(vault.hasUnfinishedLocalErase())
            XCTAssertFalse(FileManager.default.fileExists(atPath: vault.localEraseJournalURL.path))
            await Task.yield()
            vault.endManagementSession()
        }
        func refusal(_ word: String, _ authenticator: ManagementAuthenticator) async -> (any Error)? {
            do {
                try await vault.eraseLocalLibrary(confirmation: word, language: .english, using: authenticator)
                return nil
            } catch { return error }
        }
        let denied = await refusal("ERASE", ManagementAuthenticator { _ in false }), mistyped = await refusal("erase", .allow)
        XCTAssertEqual(denied as? LocalVaultEraseError, .authenticationRequired)
        XCTAssertEqual(mistyped as? LocalVaultEraseError, .confirmationMismatch)
        vault.endManagementSession()
        let locked = await refusal("ERASE", .allow)
        guard case .managementAuthenticationRequired? = locked as? VaultError else { return XCTFail("\(String(describing: locked))") }
        XCTAssertEqual(steps.withLock { $0 }, [])
        XCTAssertNotNil(library.keys.appKey)

        try vault.beginManagementSession(using: .allow)
        let error = await refusal("ERASE", .allow)
        XCTAssertNil(error)
        XCTAssertEqual(steps.withLock { $0 }, ["farewell", "stop"])
        XCTAssertNil(library.keys.appKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.paths.directory.path))
        try vault.recoverInterruptedLocalErase()
        XCTAssertEqual(steps.withLock { $0 }, ["farewell", "stop"])
    }

    func testVaultQuiescingCancelsRequestsAndCleansDeliveriesBeforeBackupAndKeySteps() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyLocalEraseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dataRoot = root.appendingPathComponent("local-data", isDirectory: true)
        for name in ["client-config-backups", "credential-discovery", "restore-safety", "backup-pending-uploads", "opaque-old-data"] {
            let directory = dataRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("SYNTHETIC_ERASE_DATA".utf8).write(to: directory.appendingPathComponent("opaque"))
        }
        let deliveryManager = try FileDeliveryManager(
            rootURL: root.appendingPathComponent("deliveries", isDirectory: true)
        )
        let vault = Vault(
            store: try VaultStore(path: root.appendingPathComponent("vault.db").path),
            key: SymmetricKey(size: .bits256),
            fileDeliveryManager: deliveryManager
        )
        let machine = vault.approvalRequests
        machine.configureAuthentication { _ in true }
        let request = BrokerApprovalOperationRequest(
            operationID: "erase-read", credentialID: "credential", targetID: "credential",
            operation: .read, payloadDigest: String(repeating: "a", count: 64)
        )
        let approved = try machine.submit(request, trustedCredentialDeadline: .none)
        _ = try machine.decide(
            requestID: approved.requestID, capability: approved.capability,
            decision: .timedAllow(duration: 30)
        )
        let pending = try machine.submit(.init(
            operationID: "erase-write", credentialID: "credential", targetID: "credential",
            operation: .create, payloadDigest: String(repeating: "b", count: 64)
        ), trustedCredentialDeadline: .none)
        try vault.brokerRequests.register(requestID: "pending", capability: "capability")
        let delivery = try deliveryManager.materialize(
            credentialID: "credential",
            bytes: Data("temporary-secret".utf8)
        )
        let destructiveSteps = LifecycleActionRecorder()
        let coordinator = vault.makeLocalEraseCoordinator(
            journal: MemoryLocalVaultEraseJournalStore(),
            deleteEncryptedData: {
                XCTAssertTrue(try vault.isAgentAccessPaused())
                XCTAssertEqual(
                    vault.brokerRequests.status(requestID: "pending", capability: "capability"),
                    .cancelled
                )
                XCTAssertFalse(FileManager.default.fileExists(atPath: delivery.url.path))
                XCTAssertNil(machine.timedAllowanceDeadline(credentialID: "credential"))
                XCTAssertEqual(try machine.status(
                    requestID: approved.requestID, capability: approved.capability
                ), .cancelled)
                XCTAssertEqual(try machine.status(
                    requestID: pending.requestID, capability: pending.capability
                ), .cancelled)
                XCTAssertThrowsError(try vault.brokerCredentialCatalog(cancellation: .init()))
                try FileManager.default.removeItem(at: dataRoot)
                destructiveSteps.append(.deleteData)
            },
            deleteLocalKey: {
                XCTAssertFalse(FileManager.default.fileExists(atPath: dataRoot.path))
                destructiveSteps.append(.deleteKey)
            }
        )

        try coordinator.erase(
            confirmation: LocalVaultEraseLanguage.simplifiedChinese.confirmationText,
            language: .simplifiedChinese,
            using: .allow
        )

        XCTAssertEqual(destructiveSteps.values, [.deleteData, .deleteKey])
    }
}

private enum LifecycleAction: String, CaseIterable {
    case quiesceOperations
    case cleanupDeliveries
    case deleteData
    case deleteKey
}

/// Deleting the key really removes it, so a crash after that step leaves a
/// sealed checkpoint that can no longer be verified, as on a real Mac.
private final class LifecycleHarness {
    let journal = MemoryLocalVaultEraseJournalStore()
    let key: SymmetricKey
    var appKey: SymmetricKey?
    var appKeyFailure: Error?
    private(set) var actions: [LifecycleAction] = []
    private var crashAfter: LifecycleAction?
    lazy var coordinator = LocalVaultEraseCoordinator(
        journal: journal,
        actions: .init(
            quiesceOperations: { try self.perform(.quiesceOperations) },
            cleanupDeliveries: { try self.perform(.cleanupDeliveries) },
            deleteEncryptedData: { try self.perform(.deleteData) },
            deleteLocalKey: {
                self.appKey = nil
                try self.perform(.deleteKey)
            }
        ),
        appKey: {
            if let failure = self.appKeyFailure { throw failure }
            return self.appKey
        }
    )

    init(crashAfter: LifecycleAction? = nil, key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.crashAfter = crashAfter
        self.key = key
        appKey = key
    }

    /// A checkpoint as this App writes it under its key.
    func sealed(_ state: LocalVaultEraseState) -> LocalVaultEraseJournalRecord {
        LocalVaultEraseJournalAuthentication.seal(state, nonce: LocalVaultEraseJournalAuthentication.newNonce(), using: key)
    }

    private func perform(_ action: LifecycleAction) throws {
        actions.append(action)
        if crashAfter == action {
            crashAfter = nil
            throw LifecycleTestError.injected
        }
    }
}

private final class MemoryLocalVaultEraseJournalStore: LocalVaultEraseJournalStore {
    private var record: LocalVaultEraseJournalRecord?
    private(set) var saved: [LocalVaultEraseJournalRecord] = []
    /// Fails saving this checkpoint once, as a crash right before it would.
    var failingSave: LocalVaultEraseState?

    func load() throws -> LocalVaultEraseJournalRecord? { record }
    func save(_ record: LocalVaultEraseJournalRecord) throws {
        if failingSave == record.state {
            failingSave = nil
            throw LifecycleTestError.injected
        }
        self.record = record
        saved.append(record)
    }
    func clear() throws { record = nil }
}

private enum LifecycleTestError: Error, Equatable {
    case injected
}

private final class LifecycleActionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [LifecycleAction] = []

    var values: [LifecycleAction] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func append(_ action: LifecycleAction) {
        lock.lock(); storage.append(action); lock.unlock()
    }
}
