import CryptoKit
import Foundation

public enum LocalVaultEraseState: String, Codable, Equatable, Sendable {
    case confirmed
    case operationsQuiesced
    case deliveriesCleared
    // Decode the former checkpoint so interrupted local erases still recover.
    case backupsStopped
    case dataDeleted
    case keyDeleted
}

public enum LocalVaultEraseError: Error, Equatable, LocalizedError {
    case authenticationRequired
    case confirmationMismatch
    /// The journal is unauthenticated, malformed or does not match the App
    /// key. Nothing was deleted; the owner has to erase again or discard it.
    case unverifiedJournal
    /// The journal is sealed: an erase the owner confirmed has begun, so it
    /// cannot be discarded and only completing it resolves it.
    case eraseUnfinished

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired:
            return "Erasing Ask Key requires system authentication."
        case .confirmationMismatch:
            return "The erase confirmation text did not match."
        case .unverifiedJournal:
            return "Ask Key can't verify an unfinished erase and stopped safely."
        case .eraseUnfinished:
            return "An erase Ask Key started has not finished."
        }
    }
}

public struct LocalVaultEraseActions: Sendable {
    let quiesceOperations: @Sendable () throws -> Void
    let cleanupDeliveries: @Sendable () throws -> Void
    let deleteEncryptedData: @Sendable () throws -> Void
    let deleteLocalKey: @Sendable () throws -> Void

    public init(
        quiesceOperations: @escaping @Sendable () throws -> Void,
        cleanupDeliveries: @escaping @Sendable () throws -> Void,
        deleteEncryptedData: @escaping @Sendable () throws -> Void,
        deleteLocalKey: @escaping @Sendable () throws -> Void
    ) {
        self.quiesceOperations = quiesceOperations
        self.cleanupDeliveries = cleanupDeliveries
        self.deleteEncryptedData = deleteEncryptedData
        self.deleteLocalKey = deleteLocalKey
    }
}

public enum LocalVaultEraseLanguage: Sendable {
    case simplifiedChinese
    case english

    public var confirmationText: String {
        switch self {
        case .simplifiedChinese: return "抹除" // i18n-literal: Preserve the Chinese erase-confirmation input until #83.
        case .english: return "ERASE"
        }
    }
}

/// The owner has confirmed a local erase: the system authentication and the
/// typed word were right, and nothing refuses it any more.
public struct LocalVaultEraseConfirmation: Sendable {
    fileprivate init() {}
}

/// Runs and recovers a local erase. The journal records each checkpoint;
/// recovery acts on a checkpoint that leads to deleting data or the App key
/// only when the App sealed it under the current App key, so another process
/// cannot start an erase by writing the journal.
public final class LocalVaultEraseCoordinator: @unchecked Sendable {
    static let authenticationReason = "Erase the local Ask Key vault"
    private typealias Authentication = LocalVaultEraseJournalAuthentication
    private let journal: LocalVaultEraseJournalStore
    private let actions: LocalVaultEraseActions
    private let appKey: () throws -> SymmetricKey?
    private let lock = NSLock()

    /// `appKey` returns nil only when the App key is confirmed missing.
    public init(
        journal: LocalVaultEraseJournalStore,
        actions: LocalVaultEraseActions,
        appKey: @escaping () throws -> SymmetricKey?
    ) {
        self.journal = journal
        self.actions = actions
        self.appKey = appKey
    }

    public func erase(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) throws {
        try erase(confirm(confirmation, language: language, using: authenticator))
    }

    func confirm(
        _ confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) throws -> LocalVaultEraseConfirmation {
        guard authenticator.confirm(reason: Self.authenticationReason) else {
            throw LocalVaultEraseError.authenticationRequired
        }
        guard confirmation == language.confirmationText else {
            throw LocalVaultEraseError.confirmationMismatch
        }
        return LocalVaultEraseConfirmation()
    }

    func erase(_: LocalVaultEraseConfirmation) throws {
        lock.lock()
        defer { lock.unlock() }
        try startErase()
    }

    /// The owner confirms the erase an unverified journal asked for, with
    /// the same system authentication and typed confirmation as `erase`.
    /// Without a journal there is nothing to confirm and nothing is deleted.
    public func confirmUnverifiedErase(
        confirmation: String,
        language: LocalVaultEraseLanguage,
        using authenticator: ManagementAuthenticator
    ) throws {
        _ = try confirm(confirmation, language: language, using: authenticator)
        lock.lock()
        defer { lock.unlock() }
        do {
            guard try journal.load() != nil else { return }
        } catch LocalVaultEraseError.unverifiedJournal {}
        try startErase()
    }

    /// Continues, after system authentication, an erase the owner already
    /// confirmed that stopped partway. Acts only on a sealed journal, as
    /// recovery does; any other journal throws `unverifiedJournal`.
    public func retryUnfinishedErase(using authenticator: ManagementAuthenticator) throws {
        guard authenticator.confirm(reason: Self.authenticationReason) else {
            throw LocalVaultEraseError.authenticationRequired
        }
        lock.lock()
        defer { lock.unlock() }
        try recoverLocked()
    }

    /// Discards a journal the App cannot verify and deletes nothing else.
    /// Throws `eraseUnfinished` for a sealed journal, which stays, and the
    /// key-read error when it cannot tell; neither clears anything.
    public func discardUnverifiedJournal() throws {
        lock.lock()
        defer { lock.unlock() }
        if let record = try? journal.load(), let key = try appKey(),
           Authentication.verifies(record, using: key) {
            throw LocalVaultEraseError.eraseUnfinished
        }
        try journal.clear()
    }

    /// Whether an erase the owner confirmed has begun and not finished.
    /// False when it cannot tell; discarding still refuses in that case.
    public func hasSealedJournal() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let record = (try? journal.load()) ?? nil, let key = (try? appKey()) ?? nil else { return false }
        return Authentication.verifies(record, using: key)
    }

    /// Completes an interrupted erase the App sealed, without prompting again.
    /// Every action is idempotent because a process can terminate after an
    /// action succeeds but before the next checkpoint is saved. Throws
    /// `unverifiedJournal`, and deletes nothing, for any other journal.
    public func recoverIfNeeded() throws {
        lock.lock()
        defer { lock.unlock() }
        try recoverLocked()
    }

    private func recoverLocked() throws {
        guard let record = try journal.load() else { return }
        // Only the journal itself remains after the App key was deleted.
        if record.state == .keyDeleted {
            try journal.clear()
            return
        }
        guard let key = try appKey() else {
            // The App key is deleted last, after every other key item, so an
            // erase interrupted right after deleting it has only the journal
            // left. Clearing it deletes nothing, whoever wrote it.
            guard record.state == .dataDeleted else { throw LocalVaultEraseError.unverifiedJournal }
            try journal.clear()
            return
        }
        guard Authentication.verifies(record, using: key), let nonce = record.nonce else {
            throw LocalVaultEraseError.unverifiedJournal
        }
        try recoverForward(from: record.state, nonce: nonce, key: key)
    }

    /// Writes a new sealed checkpoint and runs every step. Without an App key
    /// there is nothing to seal with; those checkpoints are unverified, so an
    /// interruption asks the owner again instead of recovering by itself.
    private func startErase() throws {
        let key = try appKey()
        let nonce = Authentication.newNonce()
        try save(.confirmed, nonce: nonce, key: key)
        try recoverForward(from: .confirmed, nonce: nonce, key: key)
    }

    private func recoverForward(from start: LocalVaultEraseState, nonce: Data, key: SymmetricKey?) throws {
        var state = start
        while true {
            switch state {
            case .confirmed:
                try actions.quiesceOperations()
                state = .operationsQuiesced
            case .operationsQuiesced:
                try actions.cleanupDeliveries()
                state = .deliveriesCleared
            case .deliveriesCleared, .backupsStopped:
                try actions.deleteEncryptedData()
                state = .dataDeleted
            case .dataDeleted:
                try actions.deleteLocalKey()
                state = .keyDeleted
            case .keyDeleted:
                try journal.clear()
                return
            }
            try save(state, nonce: nonce, key: key)
        }
    }

    private func save(_ state: LocalVaultEraseState, nonce: Data, key: SymmetricKey?) throws {
        try journal.save(key.map { Authentication.seal(state, nonce: nonce, using: $0) }
            ?? LocalVaultEraseJournalRecord(unauthenticated: state))
    }
}
