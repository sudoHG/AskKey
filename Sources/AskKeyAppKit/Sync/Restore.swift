import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// What the library that a recovery key opens is to a restore.
enum SyncRestoreAnswer: Equatable, Sendable {
    /// The key opens no library of this iCloud account.
    case doesNotOpen
    /// It opened one, and was replaced or removed on this date.
    case keyEnded(Date)
    /// Only an update can tell.
    case needsNewerVersion
    /// The person has to choose a side (`SyncRestoreReader.choose`).
    case fork(SyncOpenFork)
    /// `isChanged`: a side that was chosen is gone since, so this is not what the choice was made for.
    case preview(SyncRestorePreview, isChanged: Bool)
}

private extension SyncTransportError {
    /// As the error of a single record, it says nothing about it, and another scan may get it.
    var passes: Bool {
        switch self {
        case .networkUnavailable, .rateLimited: true
        default: false
        }
    }
}

/// Reads a library for a restore (credential-sync spec → Recovery key, rotation and restore), while this Mac is in none. It
/// has a transport of its own, which only lists libraries and scans them, and stores nothing but the stage of its last scan.
///
/// The gate tells one listener that its traffic has to stop, so there is no coordinator while a reader exists, nor another
/// reader: `stop` one before the next is made. A gate that closes ends only the call that runs.
actor SyncRestoreReader {
    private final class Sink: SyncInboundSink, @unchecked Sendable {
        let vault: Vault
        // Under the gate lock.
        var isStopped = false

        init(_ vault: Vault) { self.vault = vault }

        func stage(_ page: SyncInboundPage) throws { try vault.stageSyncRestore(page.records) }
        /// A scan has none.
        func saveTransportState(_ state: Data) throws { throw SyncTransportError.other }
    }

    /// The library that the key opens, by the last complete scan of it.
    private struct Library {
        let key: SyncRecoveryKey
        let statements: SyncRestoreStatements
        /// The items that CloudKit could not hand over.
        let unread: Set<SyncID>
        var chosen: Set<SyncDigest>
        var fork: SyncOpenFork?
    }

    private let vault: Vault
    private let transport: any SyncTransport
    private let sink: Sink
    private let userRecordName: String
    private let ownDevice: DeviceID
    private var library: Library?
    /// What the last answer was made of, if it was a preview.
    private var inventory: SyncRestoreInventory?
    /// The deadline of the next scan.
    private var limit = SyncTransportDeadline.standard
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Nil if `backend` has no sync transport. `userRecordName` is the account whose libraries it reads.
    init?(vault: Vault, backend: any DeviceServicesBackend, userRecordName: String, ownDevice: DeviceID) {
        let sink = Sink(vault)
        guard let transport = backend.makeSyncTransport(state: nil, sink: sink) else { return nil }
        (self.vault, self.sink, self.transport, self.userRecordName, self.ownDevice) = (vault, sink, transport, userRecordName, ownDevice)
        // Called under the gate lock, never inside a storage transaction.
        vault.deviceAccess.onSyncTrafficStop(for: sink) { transport.cancelAll() }
    }

    /// Cancels what is running, and returns once it has ended, with an empty stage. Nothing runs afterwards.
    func stop() async {
        vault.deviceAccess.serialized { sink.isStopped = true }
        vault.deviceAccess.endSyncTrafficStop(for: sink)
        transport.cancelAll()
        await turn()
        (library, inventory) = (nil, nil)
        // A binding that stands by now has cleared it.
        try? vault.clearSyncRestoreStage()
        passTurn()
    }

    /// Finds the library that the typed key opens, and reads it. A typo throws before anything is asked. A key is made for
    /// one library, so the first that it opens is the one. If it opens none, a library that could not be read may be it, and
    /// why it could not is thrown.
    func find(_ text: String) async throws -> SyncRestoreAnswer {
        let key = try BackupRecoveryKey(parsing: text)
        return try await serialized { permit in
            self.library = nil
            var failure: SyncTransportError?, isNewer = false
            for zone in try await self.transport.libraryZones(permit: permit).sorted() {
                let unread: Set<SyncID>
                do throws(SyncTransportError) { unread = try await self.scan(zone, permit) } catch {
                    switch error {
                    // The next one could not be read either.
                    case .cancelled, .stalePermit, .accountUnavailable, .notResponding, .rateLimited: throw error
                    default: failure = failure ?? error
                    }
                    continue
                }
                let answer = try self.open(key.syncKey(for: zone), unread: unread, choosing: [])
                if self.library != nil { return answer }
                isNewer = isNewer || answer == .needsNewerVersion
            }
            if let failure { throw failure }
            return isNewer ? .needsNewerVersion : .doesNotOpen
        }
    }

    /// The person picked this side of the fork that was shown last. If this throws, they can pick again.
    func choose(_ branch: SyncForkBranch) async throws -> SyncRestoreAnswer {
        try await serialized { permit in
            guard let before = self.library, before.fork?.branches.contains(branch) == true else {
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            do {
                self.library?.chosen.insert(branch.child)
                let answer = try self.answer()
                try permit.checked {}
                return answer
            } catch {
                self.library = before
                throw error
            }
        }
    }

    /// Reads the library again that `find` opened, with the same choices: right before its content takes the place of what
    /// is here, or once a call that failed can go on.
    func readAgain() async throws -> SyncRestoreAnswer {
        try await serialized { permit in
            guard let library = self.library else { throw SyncCoordinatorError.changeNoLongerApplies }
            // Until the scan is complete, no choice may be answered from the stage.
            self.library?.fork = nil
            let unread = try await self.scan(library.key.libraryID, permit)
            return try self.open(library.key, unread: unread, choosing: library.chosen)
        }
    }

    /// Looks again at what the last scan staged, once something here has changed.
    func lookAgain() async throws -> SyncRestoreAnswer { try await serialized { _ in try self.answer() } }

    /// Puts what the last answer said in the place of the credentials here, and begins `founding` (`Vault.commitSyncRestore`).
    func commit(_ preview: SyncRestorePreview, founding: SyncFounding, session: UInt64,
                renameSuffix: @Sendable (_ mac: String, _ number: Int) -> String) async throws {
        await turn()
        defer { passTurn() }
        guard let inventory else { throw SyncMergeError.changed }
        try vault.commitSyncRestore(preview, with: inventory, founding: founding.libraryID, as: founding.founder,
                                    userRecordName: founding.userRecordName, session: session, under: try permit(),
                                    renameSuffix: renameSuffix)
    }

    // MARK: Reading

    /// Stages the whole zone, and returns the items that CloudKit could not hand over: there may be no Mac left to save them
    /// again. An error that passes says nothing about the item, and any other record may be a Remove or the recovery envelope,
    /// so the scan is incomplete then.
    private func scan(_ zone: SyncID, _ permit: SyncAccountPermit) async throws(SyncTransportError) -> Set<SyncID> {
        inventory = nil
        do { try permit.checked { try vault.clearSyncRestoreStage() } } catch { throw error as? SyncTransportError ?? .other }
        let limit = limit, unread: [SyncUnreadRecord]
        do { unread = try await transport.scanZone(zone: zone, permit: permit, limit: limit, sink: sink) } catch {
            // It starts over each time, so the next one gets more (credential-sync spec → Sending → Slow fetches).
            if error == .timedOut { self.limit = min(limit * 2, .seconds(3_600)) }
            throw error
        }
        var items = Set<SyncID>()
        for record in unread {
            guard case .item(let id)? = SyncRecordName(text: record.name), !record.error.passes else { throw record.error }
            items.insert(id)
        }
        return items
    }

    /// Reads the stage as the library of `key`, if it opens an envelope there.
    private func open(_ key: SyncRecoveryKey, unread: Set<SyncID>, choosing chosen: Set<SyncDigest>) throws -> SyncRestoreAnswer {
        let rows = try vault.syncRestoreRows()
        let envelopes = try SyncRestoreEnvelopes(rows, key: key, load: vault.syncRestoreRecord)
        guard !envelopes.opened.isEmpty else { return envelopes.isNewer ? .needsNewerVersion : .doesNotOpen }
        library = Library(key: key, statements: try SyncRestoreStatements(rows, envelopes: envelopes.opened, key: key,
                                                                          load: vault.syncRestoreRecord), unread: unread, chosen: chosen)
        return try answer()
    }

    /// What the last scan and the choices so far say.
    private func answer() throws -> SyncRestoreAnswer {
        library?.fork = nil
        inventory = nil
        guard var library else { return .doesNotOpen }
        let statements = library.statements
        if statements.isNewer { return .needsNewerVersion }
        // What was chosen may be gone since. Then the person is asked again, if there still is a fork.
        let isChanged = (try? statements.chain(choosing: library.chosen)) == nil
        if isChanged {
            library.chosen = []
            self.library?.chosen = []
        }
        guard let chain = try statements.chain(choosing: library.chosen) else { return .doesNotOpen }
        if let fork = try statements.openFork(on: chain, choosing: library.chosen) {
            self.library?.fork = fork
            return .fork(fork)
        }
        if let date = statements.keyEnded(on: chain) { return .keyEnded(date) }
        let inventory = try inventory(library, on: chain), preview = try vault.previewSyncRestore(inventory)
        self.inventory = inventory
        return .preview(preview, isChanged: isChanged)
    }

    private func inventory(_ library: Library, on chain: SyncChain) throws -> SyncRestoreInventory {
        let epochKeys = library.statements.epochKeys(on: chain)
        let records = try SyncRestoreRecords(vault.syncRestoreRows(), on: chain, rejected: library.statements.rejected(by: chain),
                                             epochKeys: epochKeys, load: vault.syncRestoreRecord)
        let staged = SyncLibraryInventory(
            libraryID: chain.libraryID, tip: chain.tip.digest, eligibility: records.eligibility, records: Array(records.items.values),
            newerRecords: records.newer.count) { staged in
                guard let record = staged.record,
                      case .version(let version, let wrapEpoch) = record.item(on: chain, epochKeys: epochKeys)
                else { throw SyncMergeError.changed }
                return SyncInboundItem(version: version, wrapEpoch: wrapEpoch, systemFields: record.systemFields)
            }
        return SyncRestoreInventory(
            library: staged, tipDate: chain.tip.createdAt, ownDevice: ownDevice, heads: Array(records.heads.values),
            unreadable: records.unreadable.union(library.unread), newer: records.newer,
            otherMissing: library.statements.missing + records.missingHeads, otherNewer: records.otherNewer)
    }

    // MARK: One at a time

    /// `verifyStorage` is asked at every check, under the gate lock.
    private func permit() throws -> SyncAccountPermit {
        do {
            let send = try vault.deviceAccess.permit { [sink] in try !sink.isStopped && !sink.vault.isInSyncLibrary() }
            return SyncAccountPermit(send, userRecordName: userRecordName)
        } catch { throw SyncTransportError.stalePermit }
    }

    /// Nothing that ended meanwhile gives an answer.
    private func serialized(_ body: (SyncAccountPermit) async throws -> SyncRestoreAnswer) async throws -> SyncRestoreAnswer {
        await turn()
        defer { passTurn() }
        let permit = try permit()
        try permit.checked {}
        let answer = try await body(permit)
        try permit.checked {}
        return answer
    }

    private func turn() async {
        if isBusy { await withCheckedContinuation { waiting.append($0) } }
        isBusy = true
    }

    private func passTurn() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}
