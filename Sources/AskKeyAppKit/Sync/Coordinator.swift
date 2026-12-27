import AskKeyDevices
import AskKeyVault
import Foundation

enum SyncCoordinatorError: Error, Equatable {
    /// The state the chain reached no longer allows the change, so nothing was signed.
    case changeNoLongerApplies
    /// The path stops at a fork, and appending would only add to it.
    case forkOpen
    /// The server kept refusing the tip that it had just returned.
    case tipKeepsMoving
    /// The chain goes on in a format this version cannot read, so it sends nothing.
    case needsNewerVersion
    /// This Mac lacks the newest epoch key, so nobody could accept the envelopes it would issue.
    case epochKeyMissing
    /// The draft's transcript or epoch keys do not fit its body, so its envelopes would be refused.
    case invalidDraft
    /// The last complete fetch is not applied, so this Mac does not rely on what its library holds.
    case notApplied
    /// CloudKit does not have the head that a statement was to name: this Mac may send none now, or the server kept showing
    /// it another one.
    case headNotSaved
}

/// Credential sync with one library (credential-sync spec → Transport seam, Membership statements, Receiving): it
/// reads the zone into `sync_inbound`, follows the chain, applies the items, and appends to the chain. It is
/// created only once `Vault.beginSyncBinding` has started a binding, and works for that binding alone.
///
/// Its operations run one at a time, each in a `Turn` of its own and under one permit, which checks the gate, the
/// iCloud account and the binding. A sync row is written only inside `Turn.checked`, or by what checks `Turn.permit`
/// itself, so once any of the three ends, or the coordinator stops, what an operation still learns is dropped and it throws
/// `stalePermit` or `cancelled`. The counters are the exception, on purpose: what `SyncCounterSource` reserves, first in the
/// Keychain and then in its row, asks for no permit, because it outlives the binding.
actor SyncCoordinator {
    /// Anything may read it. A sync row is written only inside `Turn.checked`, or by what checks `Turn.permit` itself, but
    /// for the counters' and the digests of a merge plan, whose transaction checks that this binding still waits to merge.
    let vault: Vault
    let clock: any DeviceClock
    private let identity: any DeviceIdentity
    private let transport: any SyncTransport
    private let sink: Sink
    let libraryID: SyncID
    private let userRecordName: String
    /// The most sealed bytes that a pass over the staged records holds at once.
    private let budget: Int
    var bindingID: Data { sink.binding }
    let counters: SyncCounterSource

    /// The chain as last followed; nil until this Mac's own Found or Add is on it.
    private(set) var pass: SyncChainPass?
    /// The permit of the last complete read, kept only to ask whether anything has ended since (`isComplete`).
    private var completed: SyncPermit?
    /// What the item pass of the last read reports, or why it ended. Empty while a read runs.
    private(set) var items: Result<SyncItemPass.Report, any Error> = .success(.init())
    /// The same of the last pass that ended, for the status, which must not change with every fetch that starts.
    private var reported: Result<SyncItemPass.Report, any Error> = .success(.init())
    /// The grants that cover the stored append, of those this run of the App was given.
    var grants: [SyncSignatureGrant] = []
    /// An append that no caller was told is on the chain, until `finishAppend` tells it.
    var settled: SyncStatement?
    private var isBusy = false
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []

    /// The deadline of the next scheduled fetch, or of a joining Mac's next scan (credential-sync spec → Sending → Slow
    /// fetches). It is above the standard one while the connection is slow.
    private(set) var fetchLimit = SyncTransportDeadline.standard
    private(set) var isFetchingSlowly = false
    /// A read of this coordinator has reached the server's current state.
    private(set) var hasFetched = false
    /// Why the last fetch failed, or what else a call found that ends sync until a fetch succeeds; nil once one has, or once
    /// the call that did not respond has returned. That the library is gone stays true until then, whatever fails next.
    private var fetchFailure: SyncTransportError? {
        didSet { if oldValue == .zoneMissing, fetchFailure != nil { fetchFailure = oldValue } }
    }
    /// What CloudKit or the network asked every call to wait for.
    let wait: SyncTransportWait
    /// What the send cycle keeps between two batches (`SendState.swift`).
    var sending = SyncSendState()
    /// By member, or by a Mac that left with a final head, the items its last head lists in a version that is not here, each
    /// since the applied fetch that first missed it. Empty until a fetch of this run is applied.
    private(set) var missing: [SyncDigest: [SyncID: Date]] = [:]
    /// Since when each pending Leave waits for its final head, or for a version that one names (`Rotation.swift`).
    var leaveWaits: [SyncDigest: Date] = [:]
    /// How many pages had been committed when a pass last processed all that was staged.
    private var processedPages = 0

    /// Nil unless a binding stands and `backend` has a sync transport. `identity` is this Mac's own, not
    /// the one wrapped for phone pairing; its approval key is reached only through a grant. `wait` is the binding's, which
    /// outlives this coordinator.
    init?(vault: Vault, backend: any DeviceServicesBackend, identity: any DeviceIdentity, wait: SyncTransportWait = SyncTransportWait(),
          budget: Int = SyncStagedRow.budget) throws {
        guard let binding = try vault.syncBinding(), !binding.hasEnded, let id = binding.id, let account = binding.userRecordName,
              let library = SyncID(rawValue: binding.libraryID) else { return nil }
        // Before the transport, which holds it only weakly; this object keeps both.
        let sink = Sink(vault: vault, binding: id)
        guard let transport = backend.makeSyncTransport(state: try vault.syncTransportState().map { (library, $0) }, sink: sink) else {
            return nil
        }
        self.vault = vault
        self.identity = identity
        self.wait = wait
        self.transport = transport
        clock = backend.clock
        libraryID = library
        userRecordName = account
        self.sink = sink
        self.budget = budget
        counters = SyncCounterSource(vault: vault, device: DeviceID(messagePublicKey: identity.messagePublicKey))
        // Called under the gate lock, never inside a storage transaction.
        vault.deviceAccess.onSyncTrafficStop(for: sink) { transport.cancelAll() }
    }

    /// Every page up to the server's current state is staged, and nothing has ended since. Any failed
    /// read clears it until the next complete one.
    var isComplete: Bool { (try? completed?.checked { true }) == true }

    /// The last complete fetch is *applied* (credential-sync spec → Transport seam → Applied): every record it staged
    /// was processed or is kept staged by rule. Only this lets later work rely on what the library here holds, or on a
    /// record's absence. A read ends it until its own items are done, and so does one that fails. Always false on a Mac
    /// that is not a member yet, which applies nothing.
    var isApplied: Bool { isComplete && (try? items.get().isApplied) == true }

    /// What there is to say about sync now. It asks nobody and changes nothing, but it opens every stored row, so ask
    /// after a fetch and not all the time.
    var status: SyncStatus {
        get throws {
            let stored = try vault.syncStoredStatus(), sends = try vault.syncOutboundStatus(writer: counters.device), now = clock.now()
            let report = try? reported.get()
            let isStorageFailing = if case .failure(let error) = reported { !(error is SyncTransportError) } else { false }
            let isBound = vault.deviceAccess.isVerified(account: userRecordName)
            let isWaiting = processedPages != vault.deviceAccess.serialized { sink.pages }
            let repairs = try repairCounts
            return SyncStatus(
                account: isBound.map { $0 ? .bound : .other } ?? .unverified, fetchFailure: fetchFailure, hasFetched: hasFetched,
                isOverQuota: sending.isOverQuota,
                isSlow: fetchLimit > SyncTransportDeadline.standard, lastSync: stored.lastSync,
                freeze: stored.freeze, needsNewerVersion: pass?.needsNewerVersion ?? false,
                newerFormatCount: (report?.newerFormats ?? 0) + stored.newerContentCount, setAsideCount: stored.setAsideCount,
                undecidedCount: report?.undecided ?? 0,
                failing: stored.failures.filter { $0.value >= SyncItemPass.failureLimit }.keys.sorted(),
                failedOfferCount: report?.failedOffers ?? 0, unreadableItems: stored.unreadableItems,
                unreadableHeads: stored.unreadableHeads, unreadableHolds: stored.unreadableHolds,
                unreadableDepartureCount: stored.unreadableDepartureCount,
                isCounterMarkRefused: report?.isCounterMarkRefused ?? false, isStorageFailing: isStorageFailing,
                waitingCount: sends.waiting.count, repairCount: repairs.waiting, repeatedRepairCount: repairs.repeated,
                membersBehind: try pass?.membersBehind(in: vault) ?? [], olderEpochCount: try pass?.olderEpochCount(in: vault) ?? 0,
                confirmedCount: sends.confirmedCount, itemCount: sends.itemCount,
                notSynced: try notSynced(sends), unreadableSendCount: sends.unreadableCount,
                isBuildFailing: sending.buildFailure != nil || report?.buildFailure != nil,
                missingChanges: isWaiting ? [] : Set(missing.filter { _, items in
                    items.values.contains { now.timeIntervalSince($0) >= SyncStatus.missingWait }
                }.keys),
                recoveryKey: try recoveryKey, restoredLibrary: try restoredLibrary(sends), followsChain: pass != nil)
        }
    }

    /// What this Mac follows. Before the first read of this run it is made from what is stored. It asks nobody, waits for no
    /// call that is out, and changes nothing.
    var known: SyncChainPass? {
        get throws {
            if let pass { return pass }
            let rows = try vault.syncChainRows(binding: bindingID)
            guard let admission = rows.binding.admission.flatMap(SyncDigest.init(rawValue:)) else { return nil }
            let window = try SyncChainPass.windows(rows, limit: budget, load: load, admission: admission, opening: nil, after: nil,
                                                   identity: identity).first
            return try SyncChainPass(rows, window: window ?? [], load: load, admission: admission, identity: identity)
        }
    }

    /// What the person has to choose between, the first fork first; empty without an open one. It asks nobody and changes
    /// nothing.
    var openForks: [SyncOpenFork] {
        get throws {
            guard let pass, pass.chain.hasOpenFork else { return [] }
            return try pass.openForks(try vault.syncChainRows(binding: bindingID), limit: budget, load: load, identity: identity)
        }
    }

    /// Cancels what is running, and returns once it has ended. Nothing runs afterwards. Stop one
    /// coordinator before creating the next.
    func stop() async {
        vault.deviceAccess.serialized { sink.isStopped = true }
        vault.deviceAccess.endSyncTrafficStop(for: sink)
        transport.cancelAll()
        await turn()
        passTurn()
    }

    /// Reads what changed, follows the chain, reads the heads and applies the items: a member through the engine. A Mac that is
    /// founding or joining reads by a scan and applies nothing. An incomplete read throws why, after doing the same
    /// with what it staged, and a complete one why its items could not be applied. A read that finds this Mac's own
    /// departure ends the binding, which `pass` then shows. A Rotate that is due follows. If that fails, this throws why
    /// only when nothing else went wrong. It may take as long as the connection needs, unless a send waits for it.
    func refresh(beforeSend: Bool = false) async throws {
        let number = sending.ask()
        try await serialized { (turn: borrowing Turn) in
            if let reason = self.wait.reason(at: self.clock.now()) { throw SyncHeldBack(reason: reason) }
            self.sending.hasCutFetch = false
            do {
                try await self.read(turn, within: beforeSend ? SyncTransportDeadline.standard : self.fetchLimit)
            } catch SyncTransportError.cancelled where self.sending.hasCutFetch {
                // Something of this Mac's that goes before it ended it, and is sent after this one (`makeRoom`).
                try await self.read(turn)
            }
            self.sending.offerAgain(after: number, at: self.clock.now(), isScheduled: !beforeSend)
            // What follows reads once more, which forgets them.
            let items = self.items
            await self.resumeRemovals(turn)
            do { try await self.rotateIfDue(turn) } catch {
                _ = try items.get()
                throw error
            }
            _ = try self.items.get()
            // It keeps nothing from being sent.
            try? self.retireEpochs(turn)
        }
    }

    /// A member's automatic purge of the Recycle Bin, after a fetch: only if that one is applied and nothing has ended it
    /// since (credential-sync spec → Local storage → Purge).
    func purgeRecycled() async throws {
        try await serialized { (turn: borrowing Turn) in
            guard self.isApplied else { return }
            try self.vault.purgeExpiredRecycledCredentials(afterFetchUnder: turn.permit)
        }
    }

    /// This Mac's head as it stands, under a fresh counter, for the send that comes next (T10b).
    func makeHead() throws -> SyncHead {
        guard isApplied, let pass else { throw SyncCoordinatorError.notApplied }
        return try pass.makeHead(of: vault, counter: counters.next, at: clock.now(), identity: signer())
    }

    // MARK: Reading

    /// `sync_inbound` and the transport state, each written in a transaction of its own, and nothing once it is stopped,
    /// whatever its caller has checked.
    private final class Sink: SyncInboundSink, @unchecked Sendable {
        let vault: Vault
        let binding: Data
        // Under the gate lock.
        var isStopped = false
        /// How many pages it has committed.
        var pages = 0

        init(vault: Vault, binding: Data) { (self.vault, self.binding) = (vault, binding) }

        func stage(_ page: SyncInboundPage) throws {
            try checkRunning()
            try vault.stageSyncPage(page, binding: binding)
            pages += 1
        }
        func saveTransportState(_ state: Data) throws {
            try checkRunning()
            try vault.saveSyncTransportState(state, binding: binding)
        }
        private func checkRunning() throws { if isStopped { throw SyncTransportError.stalePermit } }
    }

    /// `isCovered` is asked at every check, under the gate lock, and last: the binding is read on the database
    /// queue, and a grant that ends while the check waits there must count. One that ends after the check has
    /// ended after the handoff.
    func permit(while isCovered: @escaping @Sendable () -> Bool = { true }) throws -> SyncPermit {
        do {
            let send = try vault.deviceAccess.permit { [sink] in
                try !sink.isStopped && sink.vault.isSyncBindingLive(sink.binding) && isCovered()
            }
            return SyncPermit(send, libraryID: libraryID, userRecordName: userRecordName)
        } catch { throw SyncTransportError.stalePermit }
    }

    /// Throws for an incomplete read, and when the chain cannot be followed. What the items meet is in `items` alone, so
    /// that it never stops an append, which may be the Remove of a lost Mac. `limit` is a member's deadline; what comes
    /// before a send never has a longer one than the standard. A Mac that is no member yet reads the zone with a scan, which
    /// starts over each time, so all its reads get the time that the last one showed it needs, the one before a Leave
    /// included. While a wait is on it reads nothing and ends nothing.
    func read(_ turn: borrowing Turn, within limit: Duration = SyncTransportDeadline.standard) async throws {
        try wait.check(at: clock.now())
        (completed, items) = (nil, .success(.init()))
        var failure: (any Error)?, extent = SyncFetchExtent.changes
        do {
            if try vault.syncBinding()?.isMember == true {
                try await fetch(within: limit) {
                    extent = try await transport.fetch(zone: libraryID, permit: turn.permit, limit: limit, sink: sink)
                }
            } else {
                let limit = fetchLimit
                try turn.checked { try vault.clearSyncStage(binding: bindingID) }
                try await fetch(within: limit, isScan: true) {
                    // Without a single record, it is as incomplete as without a page.
                    if let unread = try await transport.scanZone(zone: libraryID, permit: turn.permit.accountPermit, limit: limit,
                                                                 sink: sink).first { throw unread.error }
                }
            }
        } catch { failure = error }
        if let own = try vault.syncBinding()?.admission.flatMap(SyncDigest.init(rawValue:)) {
            do {
                try follow(turn, admission: own)
                if failure == nil {
                    failure = try await readAgain(turn, admission: own)
                    // It is part of the fetch, and why sync does not go on until the next one.
                    if let failure { fetchFailure = failure as? SyncTransportError ?? .other }
                }
            } catch { throw failure ?? error }
        }
        if failure == nil, pass?.update.ended == nil {
            // The binding may have ended after the last page was staged, which the transport does not notice.
            try turn.checked {}
            completed = turn.permit
        }
        applyStaged(turn)
        if let failure { throw failure }
        if case .wholeZone(let named) = extent, let pass { try noteUnnamed(named, pass) }
    }

    /// Runs a fetch or scan and sets the next one's deadline: twice this one's after a timeout that committed no page, up
    /// to an hour, and the standard one after a committed page, or once all is read. Anything else says nothing about
    /// the connection. A scan reads every page again the next time, so neither the pages that arrived nor its end shorten
    /// the next one's.
    private func fetch(within limit: Duration, isScan: Bool = false, _ body: () async throws -> Void) async throws {
        let before = vault.deviceAccess.serialized { sink.pages }
        isFetchingSlowly = limit > SyncTransportDeadline.standard
        var failure: SyncTransportError?
        do {
            try await body()
            hasFetched = true
        } catch {
            note(error)
            failure = error as? SyncTransportError ?? .other
        }
        (fetchFailure, isFetchingSlowly) = (failure, false)
        if !isScan, failure == nil || vault.deviceAccess.serialized({ sink.pages }) > before {
            fetchLimit = SyncTransportDeadline.standard
        } else if failure == .timedOut {
            fetchLimit = min(max(fetchLimit, limit * 2), .seconds(3_600))
        }
        if let failure { throw failure }
    }

    /// After a statement of this Mac's own: what it removes is withdrawn at once, and nothing was fetched.
    func applyDepartures(_ turn: borrowing Turn) {
        applyItems(turn) {
            try $0.settleDepartures()
            return nil
        }
    }

    /// After a choice at a fork, or the Rotate that it owed: what waited for either applies, and is built.
    func applyStaged(_ turn: borrowing Turn) { applyItems(turn) { try $0.run() } }

    /// Reads the staged heads and runs the item pass, or a step of it, after a commit of the chain, on a Mac that is a
    /// member and still is one.
    private func applyItems(_ turn: borrowing Turn, _ step: (SyncItemPass) throws -> SyncItemPass.Report?) {
        do {
            guard let pass, try vault.syncBinding()?.isMember == true else { return }
            // Whatever fails there holds no item back.
            try? readRecoveryEnvelopes(turn, pass, isComplete: completed != nil)
            let freeze = try SyncFreeze(vault: vault, permit: turn.permit, chain: pass, isComplete: completed != nil)
            try freeze.begin()
            let heads = SyncHeadPass(vault: vault, binding: bindingID, permit: turn.permit, chain: pass, isComplete: completed != nil,
                                     budget: budget)
            let undecided = try heads.run()
            try heads.checkBranches()
            guard var report = try step(SyncItemPass(
                vault: vault, binding: bindingID, permit: turn.permit, identity: signer(), counters: counters, chain: pass,
                freeze: freeze, isComplete: completed != nil, budget: budget)) else { return }
            try heads.checkBranches()
            report.undecided += undecided
            if report.isProcessed { processedPages = vault.deviceAccess.serialized { sink.pages } }
            try noteMissing(pass, startsWaits: report.isApplied)
            if report.isApplied {
                try noteLeaves(pass)
                try turn.checked { try vault.saveSyncDate(clock.now(), binding: bindingID) }
            }
            items = .success(report)
        } catch { items = .failure(error) }
        (reported, sending.repairs) = (items, nil)
    }

    /// Whatever has arrived ends its wait, and only an applied fetch starts one: what the members' heads list, and the final
    /// heads of those that left, should be here by then.
    private func noteMissing(_ pass: SyncChainPass, startsWaits: Bool) throws {
        guard startsWaits || !missing.isEmpty else { return }
        let state = pass.chain.state, start = startsWaits ? clock.now() : nil
        let others = state.members.map(\.digest).filter { $0 != pass.update.admission }
            + (try SyncHeadPass.finalHeads(state, in: vault).filter(SyncEligibility(state: state).isFinalHead).map(\.memberAdmission))
        missing = try vault.syncMissingItems(listedBy: others).reduce(into: [:]) { missing, listed in
            for item in listed.value { missing[listed.key, default: [:]][item] = self.missing[listed.key]?[item] ?? start }
        }
    }

    func load(_ row: SyncStagedRow) throws -> SyncStagedRecord { try vault.syncStagedRecord(row, binding: bindingID) }

    /// Computes the next pass outside the gate lock, and commits it only if `isAcceptable`: one for each window of the
    /// staged statements, which is one as a rule. Only the last counts (`SyncChainPass`). `child` is a branch the person
    /// has chosen.
    func follow(_ turn: borrowing Turn, admission: SyncDigest, arriving: SyncFetchedRecord? = nil, opening own: SyncOwnEnvelope? = nil,
                choosing child: SyncDigest? = nil, if isAcceptable: (SyncChainPass) -> Bool = { _ in true }) throws {
        var rows = try vault.syncChainRows(binding: bindingID), last: SyncChainPass?
        let windows = try SyncChainPass.windows(rows, limit: budget, load: load, admission: admission, opening: own, after: pass,
                                                identity: identity)
        for (index, window) in windows.enumerated() {
            if last != nil { rows = try vault.syncChainRows(binding: bindingID) }
            var next = try SyncChainPass(rows, window: window, isLast: index == windows.count - 1, continuing: last, load: load,
                                         admission: admission, arriving: arriving, opening: own, choosing: child, after: pass,
                                         identity: identity)
            guard isAcceptable(next) else { return }
            try turn.checked { try vault.updateSyncChain(next.update, binding: bindingID) }
            next.update.statements = []
            last = next
        }
        pass = last
        settleRemovals(turn)
        if last?.update.dropsAppend == true {
            for grant in grants { grant.end() }
            grants = []
        }
        guard let appended = last?.update.appended else { return }
        for grant in grants { grant.complete(appended.body) }
        (grants, settled) = ([], appended)
    }

    /// Reads by name. Any read that fails ends completeness.
    func fetch(_ names: [SyncRecordName], _ turn: borrowing Turn) async throws -> [SyncRecordName: SyncFetchedRecord] {
        try wait.check(at: clock.now())
        do {
            return try await fetchRecords(named: names, turn)
        } catch {
            completed = nil
            throw error
        }
    }

    /// Stages what a call other than a fetch said of records, for the next pass.
    func stage(_ records: [SyncFetchedRecord], deletions: [SyncRecordName] = [], _ turn: borrowing Turn) throws {
        try turn.checked { try sink.stage(SyncInboundPage(records: records, deletions: deletions.map(\.text))) }
    }

    /// What the error of any call says for the others: how long nothing may start, and what ends completeness until a
    /// fetch succeeds again, because no later one can be better informed.
    func note(_ error: any Error) {
        wait.note(error, at: clock.now())
        guard let error = error as? SyncTransportError, [.zoneMissing, .notResponding, .accountUnavailable].contains(error) else { return }
        (fetchFailure, completed) = (error, nil)
    }

    /// Returns once the call for which others were refused has returned after all. From then on nothing is refused for it, and
    /// the status no longer says that sync has stopped, however long the next fetch takes.
    func stuckCallReturned() async {
        await transport.stuckCallReturned()
        if fetchFailure == .notResponding { fetchFailure = nil }
    }

    // MARK: Signing and sending

    /// This Mac's identity, for every signature and for the other files: its approval key signs what `grant` covers, and
    /// nothing without one.
    func signer(_ grant: SyncSignatureGrant? = nil) -> SyncSigningIdentity { SyncSigningIdentity(base: identity, grant: grant) }

    func createZone(_ turn: borrowing Turn) async throws {
        try await call { try await transport.createZone(libraryID, permit: turn.permit) }
    }

    /// Another library of the same account.
    func deleteLibrary(_ library: SyncID, _ turn: borrowing Turn) async throws {
        let permit = SyncPermit(turn.permit.accountPermit, libraryID: library)
        try await call { try await transport.deleteLibrary(library, permit: permit) }
    }

    /// Reads by name. A failure ends completeness only where `note` says so for every call, as when the zone is missing;
    /// with `fetch`, any does.
    func fetchRecords(named names: [SyncRecordName], _ turn: borrowing Turn) async throws -> [SyncRecordName: SyncFetchedRecord] {
        try await call { try await transport.fetchRecords(named: names, zone: libraryID, permit: turn.permit) }
    }

    func missingRecords(named names: [SyncRecordName], _ turn: borrowing Turn) async throws -> Set<SyncRecordName> {
        try await call { try await transport.missingRecords(named: names, zone: libraryID, permit: turn.permit) }
    }

    /// Hands `batch` over, which is made once the permit for it stands. The transport asks `isCovered` as well, up to the
    /// handoff.
    func deliver(_ batch: @autoclosure () throws -> SyncOutboundBatch, _ turn: borrowing Turn,
                 while isCovered: (@Sendable () -> Bool)?) async throws -> [SyncRecordName: SyncSendOutcome] {
        var batchPermit = turn.permit
        if let isCovered { batchPermit = try turn.checked { try permit(while: isCovered) } }
        return await transport.send(try batch(), permit: batchPermit)
    }

    /// The same in a task of its own: cancelling that one ends this call alone, and also one that has not reached the
    /// transport yet.
    func delivery(of batch: SyncOutboundBatch, _ turn: borrowing Turn) -> Task<[SyncRecordName: SyncSendOutcome], Never> {
        Task { [transport, permit = turn.permit] in await transport.send(batch, permit: permit) }
    }

    /// Ends whatever call runs, so it needs no turn. Never inside a storage transaction (`SyncTransport.cancelAll`).
    func cancelCalls() { transport.cancelAll() }

    // MARK: One at a time

    /// The turn of one operation, with the permit that it runs under. Only `serialized` makes one, for its body, and the
    /// compiler keeps it there: it cannot be copied, returned, stored or captured by an escaping closure. So whatever takes
    /// one runs within an operation, and nothing else runs meanwhile that takes one.
    ///
    /// These need none, on purpose: what only reads (`status`, `openForks`, `foundingMember`); `makeHead`, which writes
    /// nothing but its counter, and whose head goes nowhere without a turn; `signer`, which signs and stores nothing itself;
    /// what ends the call that has the turn instead of waiting for it (`makeRoom`, `noteChange`); and what `choose` and
    /// `finishAppend` do before they ask for theirs. Nor does what only keeps the state in memory, as `note`, `call` around a
    /// call that has its permit already, and `headDue`: the compiler watches over the steps that take a turn, not over that
    /// state. `stop` waits in the queue like every operation, but under no permit, because it has to work whatever has ended.
    struct Turn: ~Copyable {
        /// The one part that can be copied, so the compiler does not keep it here: it goes only into what checks it itself.
        /// Two keep it: `completed`, also after the turn, and the transport, which holds one derived from it until its own
        /// call has ended. What takes the exclusive change, as `buildSyncVersions`, `confirmSyncVersion` and the purge do,
        /// checks it within that change. Never call these inside `checked`, which holds the gate lock: a local change can
        /// hold the exclusive change while it waits for that lock, and neither would ever go on.
        let permit: SyncPermit

        fileprivate init(_ permit: SyncPermit) { self.permit = permit }

        /// Every other write of a sync row: runs `body` under the gate lock while the permit holds, or throws `stalePermit`.
        func checked<T>(_ body: () throws -> T) throws -> T { try permit.checked(body) }
    }

    /// Runs `body` once every operation that asked before it has ended, under the permit that stood when it
    /// asked: one that waited while the gate closed and opened again does not run.
    ///
    /// Write `(turn: borrowing Turn) in`: without the type, Swift 6.3 and 6.4 crash over an escaping closure in `body` that
    /// captures the turn, and do not say what is wrong.
    func serialized<T: Sendable>(_ body: (borrowing Turn) async throws -> T) async throws -> T {
        let permit = try permit()
        await turn()
        defer { passTurn() }
        try permit.checked {}
        return try await body(Turn(permit))
    }

    private func turn() async {
        if isBusy { await withCheckedContinuation { waiting.append($0) } }
        isBusy = true
    }

    private func passTurn() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}
