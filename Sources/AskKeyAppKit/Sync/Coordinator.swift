import AskKeyDevices
import AskKeyVault
import CryptoKit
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
}

/// Credential sync with one library (credential-sync spec → Transport seam, Membership statements, Receiving): it
/// reads the zone into `sync_inbound`, follows the chain, applies the items, and appends to the chain. It is
/// created only once `Vault.beginSyncBinding` has started a binding, and works for that binding alone.
///
/// Its operations run one at a time, each under one permit, which checks the gate, the iCloud account and
/// the binding. Every storage write happens inside `SyncPermit.checked`, so once any of the three ends, or
/// the coordinator stops, what an operation still learns is dropped and it throws `stalePermit` or
/// `cancelled`.
actor SyncCoordinator {
    private static let sendAttempts = 5

    private let vault: Vault
    private let clock: any DeviceClock
    private let identity: any DeviceIdentity
    private let transport: any SyncTransport
    private let sink: Sink
    private let libraryID: SyncID
    private let userRecordName: String
    /// The most sealed bytes that a pass over the staged records holds at once.
    private let budget: Int
    private var bindingID: Data { sink.binding }
    let counters: SyncCounterSource

    /// The chain as last followed; nil until this Mac's own Found or Add is on it.
    private(set) var pass: SyncChainPass?
    private var completed: SyncPermit?
    /// What the item pass of the last read reports, or why it ended. Empty while a read runs.
    private(set) var items: Result<SyncItemPass.Report, any Error> = .success(.init())
    /// The same of the last pass that ended, for the status, which must not change with every fetch that starts.
    private var reported: Result<SyncItemPass.Report, any Error> = .success(.init())
    /// The grants that cover the stored append, of those this run of the App was given.
    private var grants: [SyncSignatureGrant] = []
    /// An append that no caller was told is on the chain, until `finishAppend` tells it.
    private var settled: SyncStatement?
    private var isBusy = false
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []

    /// The deadline of the next scheduled fetch, or of a joining Mac's next scan (credential-sync spec → Sending → Slow
    /// fetches). It is above the standard one while the connection is slow.
    private(set) var fetchLimit = SyncTransportDeadline.standard
    private var isFetchingSlowly = false
    /// A read of this coordinator has reached the server's current state.
    private var hasFetched = false
    /// Why the last fetch failed; nil once one succeeded.
    private var fetchFailure: SyncTransportError?
    /// CloudKit refused the last save for its quota.
    private var isOverQuota = false
    /// By member, the items its last head lists in a version that is not here, each since the applied fetch that first
    /// missed it. Empty until a fetch of this run is applied.
    private var missing: [SyncDigest: [SyncID: Date]] = [:]
    /// How many pages had been committed when a pass last processed all that was staged.
    private var processedPages = 0

    /// Nil unless a binding stands and `backend` has a sync transport. `identity` is this Mac's own, not
    /// the one wrapped for phone pairing; its approval key is reached only through a grant.
    init?(vault: Vault, backend: any DeviceServicesBackend, identity: any DeviceIdentity, budget: Int = SyncStagedRow.budget) throws {
        guard let binding = try vault.syncBinding(), !binding.hasEnded, let id = binding.id, let account = binding.userRecordName,
              let library = SyncID(rawValue: binding.libraryID) else { return nil }
        // Before the transport, which holds it only weakly; this object keeps both.
        let sink = Sink(vault: vault, binding: id)
        guard let transport = backend.makeSyncTransport(state: try vault.syncTransportState().map { (library, $0) }, sink: sink) else {
            return nil
        }
        self.vault = vault
        self.identity = identity
        self.transport = transport
        clock = backend.clock
        libraryID = library
        userRecordName = account
        self.sink = sink
        self.budget = budget
        counters = SyncCounterSource(vault: vault, device: DeviceID(messagePublicKey: identity.messagePublicKey))
        // Called under the gate lock, never inside a storage transaction.
        vault.deviceAccess.onSyncTrafficStop { transport.cancelAll() }
    }

    /// Every page up to the server's current state is staged, and nothing has ended since. Any failed
    /// read clears it until the next complete one.
    var isComplete: Bool { (try? completed?.checked { true }) == true }

    /// The last complete fetch is *applied* (credential-sync spec → Transport seam → Applied): every record it staged
    /// was processed or is kept staged by rule. Only this lets later work rely on what the library here holds, or on a
    /// record's absence. A read ends it until its own items are done, and so does one that fails. Always false on a Mac
    /// that is not a member yet, which applies nothing.
    var isApplied: Bool { isComplete && (try? items.get().isApplied) == true }

    /// The one place that says whether content is frozen, until T9c keeps a freeze and its reason: while a fork is open,
    /// or while a member's last head has another statement at a position this Mac knows.
    var isFrozen: Bool { pass.map { $0.chain.hasOpenFork || $0.evidence.values.contains(.differs) } ?? false }

    /// What there is to say about sync now. It asks nobody and changes nothing, but it opens every stored row, so ask
    /// after a fetch and not all the time.
    var status: SyncStatus {
        get throws {
            let stored = try vault.syncStoredStatus(), now = clock.now()
            let report = try? reported.get()
            let isStorageFailing = if case .failure(let error) = reported { !(error is SyncTransportError) } else { false }
            let isBound = vault.deviceAccess.isVerified(account: userRecordName)
            let isWaiting = processedPages != vault.deviceAccess.serialized { sink.pages }
            return SyncStatus(
                account: isBound.map { $0 ? .bound : .other } ?? .unverified, fetchFailure: fetchFailure, isOverQuota: isOverQuota,
                isSlow: fetchLimit > SyncTransportDeadline.standard, lastSync: stored.lastSync,
                needsNewerVersion: pass?.needsNewerVersion ?? false,
                newerFormatCount: (report?.newerFormats ?? 0) + stored.newerContentCount, setAsideCount: stored.setAsideCount,
                undecidedCount: report?.undecided ?? 0,
                failing: stored.failures.filter { $0.value >= SyncItemPass.failureLimit }.keys.sorted(),
                failedOfferCount: report?.failedOffers ?? 0, unreadableItems: stored.unreadableItems,
                unreadableHeads: stored.unreadableHeads, isCounterMarkRefused: report?.isCounterMarkRefused ?? false,
                isStorageFailing: isStorageFailing,
                missingChanges: isWaiting ? [] : Set(missing.filter { _, items in
                    items.values.contains { now.timeIntervalSince($0) >= SyncStatus.missingWait }
                }.keys))
        }
    }

    /// Cancels what is running, and returns once it has ended. Nothing runs afterwards. Stop one
    /// coordinator before creating the next.
    func stop() async {
        vault.deviceAccess.serialized { sink.isStopped = true }
        vault.deviceAccess.onSyncTrafficStop(nil)
        transport.cancelAll()
        await turn()
        passTurn()
    }

    /// Reads what changed, follows the chain, reads the heads and applies the items: a member through the engine. A Mac that is
    /// founding or joining reads by a scan and applies nothing. An incomplete read throws why, after doing the same
    /// with what it staged, and a complete one why its items could not be applied. A read that finds this Mac's own
    /// departure ends the binding, which `pass` then shows. It may take as long as the connection needs, unless a send
    /// waits for it.
    func refresh(beforeSend: Bool = false) async throws {
        try await serialized {
            try await self.read($0, within: beforeSend ? SyncTransportDeadline.standard : self.fetchLimit)
            _ = try self.items.get()
        }
    }

    /// A member's automatic purge of the Recycle Bin, after a fetch: only if that one is applied and nothing has ended it
    /// since (credential-sync spec → Local storage → Purge).
    func purgeRecycled() async throws {
        try await serialized { permit in
            guard self.isApplied else { return }
            try self.vault.purgeExpiredRecycledCredentials(afterFetchUnder: permit)
        }
    }

    /// Whom a stored Found admits. A flow that goes on with a founding asks consent for exactly this member,
    /// head ID and name included.
    var foundingMember: SyncStatement.Member? {
        get throws {
            guard let append = try vault.syncChainRows(binding: bindingID).append,
                  case .found(let member) = try SyncStatement(bytes: append.statement).body else { return nil }
            return member
        }
    }

    /// Creates the zone and appends this Mac's Found. Called again after a failure, or after a relaunch, it
    /// sends the Found it stored and signs nothing, if `grant` covers that one (`foundingMember`).
    @discardableResult
    func found(_ member: SyncStatement.Member, approvedBy grant: SyncSignatureGrant) async throws -> SyncStatement {
        try await serialized { permit in
            if let own = try self.vault.syncChainRows(binding: self.bindingID).binding.admission.flatMap(SyncDigest.init(rawValue:)) {
                try self.follow(permit, admission: own)
                if let chain = self.pass?.chain, chain.found.digest == own { return chain.found }
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            try await self.transport.createZone(self.libraryID, permit: permit)
            if try self.vault.syncChainRows(binding: self.bindingID).append == nil {
                let draft = SyncChainDraft(body: .found(member), epochKeys: [1: SymmetricKey(size: .bits256)])
                try await self.store(draft, after: nil, as: .zero, membershipKey: SymmetricKey(size: .bits256), grant, permit)
            }
            guard let statement = try await self.send(permit, grant) else { throw DeviceIdentityError.authenticationCancelled }
            self.settled = nil
            return statement
        }
    }

    /// Follows the library from this Mac's Add, by a complete scan. False while the Add is not there.
    /// `transcript` is the enrollment's `T`, and `memberCard` the card of the Mac that adds this one.
    func join(transcript: SyncDigest, addedBy memberCard: DeviceCard) async throws -> Bool {
        try await serialized { permit in
            try await self.read(permit, within: self.fetchLimit)
            if self.pass != nil { return true }
            let rows = try self.vault.syncChainRows(binding: self.bindingID)
            let tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
            for row in rows.staged where row.name.hasPrefix("s_") {
                // `u8(count) ‖ var(envelope) * count`, and an Add issues exactly one.
                guard let record = try self.load(row).record, record.enrollmentTag == tag.rawValue,
                      let field = record.envelopes, field.first == 1, let envelope = try? SyncEnvelope(bytes: field.dropFirst(5)),
                      let opened = try? envelope.open(identity: self.identity, purpose: .member, transcript: transcript,
                                                      libraryID: self.libraryID),
                      let name = record.recordName, let body = record.body,
                      case .current(let add)? = try? SyncStatement.open(
                          record: body, name: name, libraryID: self.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                          enrollmentTag: record.enrollmentTag, membershipRecordKey: opened.membershipRecordKey),
                      (try? add.envelopes(fromField: field)) != nil, add.body.admitted?.card == self.identity.frozenCard,
                      (try? opened.accept(add, signerCard: memberCard)) != nil else { continue }
                try self.follow(permit, admission: add.digest, opening: SyncOwnEnvelope(envelope, transcript: transcript)) {
                    $0.chain.state(after: add.digest)?.admission(add.signer)?.card == memberCard
                }
                return self.pass != nil
            }
            return false
        }
    }

    /// Appends the statement that `draft` derives from the chain, and returns it once it is on the chain.
    ///
    /// A stored append is finished first, as `finishAppend` does. Then the chain is read to its end and the
    /// draft signed after it, with `grant` where the type needs an approval signature. If another statement
    /// takes the place, `draft` is asked again with the new chain and signed anew; it returns nil if the
    /// change no longer applies. When this throws after signing, the statement stays stored, because it may
    /// have reached the server, unless its size was refused: `finishAppend` says what became of it. A grant
    /// that ends before the handoff, or before the answer, shows as `stalePermit`, like any other end of the
    /// permit; `finishAppend` then tells whether the statement got through.
    ///
    /// It does not wait for a fetch that was given longer than the standard deadline: that one is cancelled and keeps
    /// the pages it committed. Before the first complete fetch it waits, because only that longer one may ever bring the
    /// chain that the append needs.
    @discardableResult
    func append(approvedBy grant: SyncSignatureGrant? = nil,
                _ draft: @escaping @Sendable (SyncChainPass) throws -> SyncChainDraft?) async throws -> SyncStatement {
        if isFetchingSlowly, hasFetched { transport.cancelAll() }
        return try await serialized { permit in
            _ = try await self.send(permit, grant)
            try await self.read(permit)
            let untold = self.settled
            for _ in 0..<Self.sendAttempts {
                if self.pass?.needsNewerVersion == true { throw SyncCoordinatorError.needsNewerVersion }
                guard let pass = self.pass, pass.update.ended == nil, let derived = try draft(pass) else {
                    throw SyncCoordinatorError.changeNoLongerApplies
                }
                if pass.chain.stopsAtFork { throw SyncCoordinatorError.forkOpen }
                try await self.store(derived, after: pass.chain.state, as: pass.update.admission,
                                     membershipKey: pass.keyring.membershipKey, grant, permit)
                if let statement = try await self.send(permit, grant) {
                    self.settled = untold
                    return statement
                }
            }
            throw SyncCoordinatorError.tipKeepsMoving
        }
    }

    /// Finishes the append that an earlier call, or an earlier run of the App, stored, and signs nothing.
    /// Returns it once it is on the chain, also when another call found it there in between; nil if there is
    /// none, or if it was dropped. It may be another caller's.
    ///
    /// A statement with an approval signature is sent again only under a live grant that covers it: the one
    /// it was signed under, or `grant`, which a relaunched flow has asked for anew. Without one, it is
    /// dropped unless a complete read finds it on the chain. A Found is then kept instead, for `found`:
    /// dropped, it could still arrive late, beside another one.
    ///
    /// A Leave that a refresh settled has ended the binding, and this with it: it shows in `pass` instead.
    func finishAppend(approvedBy grant: SyncSignatureGrant? = nil) async throws -> SyncStatement? {
        try await serialized { permit in
            let statement = try await self.send(permit, grant) ?? self.settled
            if let statement { grant?.complete(statement.body) }
            self.settled = nil
            return statement
        }
    }

    /// This Mac's head as it stands, under a fresh counter, for the send that comes next (T10b).
    func makeHead() throws -> SyncHead {
        guard isApplied, let pass else { throw SyncCoordinatorError.notApplied }
        return try pass.makeHead(of: vault, counter: counters.next, at: clock.now(), identity: identity)
    }

    // MARK: Reading

    /// `sync_inbound` and the transport state, each written in a transaction of its own.
    private final class Sink: SyncInboundSink, @unchecked Sendable {
        let vault: Vault
        let binding: Data
        // Under the gate lock.
        var isStopped = false
        /// How many pages it has committed.
        var pages = 0

        init(vault: Vault, binding: Data) { (self.vault, self.binding) = (vault, binding) }

        func stage(_ page: SyncInboundPage) throws {
            try vault.stageSyncPage(page, binding: binding)
            pages += 1
        }
        func saveTransportState(_ state: Data) throws { try vault.saveSyncTransportState(state, binding: binding) }
    }

    /// `isCovered` is asked at every check, under the gate lock, and last: the binding is read on the database
    /// queue, and a grant that ends while the check waits there must count. One that ends after the check has
    /// ended after the handoff.
    private func permit(while isCovered: @escaping @Sendable () -> Bool = { true }) throws -> SyncPermit {
        do {
            let send = try vault.deviceAccess.permit { [sink] in
                try !sink.isStopped && sink.vault.isSyncBindingLive(sink.binding) && isCovered()
            }
            return SyncPermit(send, libraryID: libraryID, userRecordName: userRecordName)
        } catch { throw SyncTransportError.stalePermit }
    }

    /// Throws for an incomplete read, and when the chain cannot be followed. What the items meet is in `items` alone, so
    /// that it never stops an append, which may be the Remove of a lost Mac. `limit` is the fetch's deadline; what comes
    /// before a send never has a longer one than the standard.
    private func read(_ permit: SyncPermit, within limit: Duration = SyncTransportDeadline.standard) async throws {
        (completed, items) = (nil, .success(.init()))
        var failure: (any Error)?
        do {
            if try vault.syncBinding()?.isMember == true {
                try await fetch(within: limit) { try await transport.fetch(zone: libraryID, permit: permit, limit: limit, sink: sink) }
            } else {
                try permit.checked { try vault.clearSyncStage(binding: bindingID) }
                try await fetch(within: limit) {
                    try await transport.scanZone(zone: libraryID, permit: permit.accountPermit, limit: limit, sink: sink)
                }
            }
        } catch { failure = error }
        if let own = try vault.syncBinding()?.admission.flatMap(SyncDigest.init(rawValue:)) {
            do { try follow(permit, admission: own) } catch { throw failure ?? error }
        }
        if failure == nil, pass?.update.ended == nil {
            // The binding may have ended after the last page was staged, which the transport does not notice.
            try permit.checked {}
            completed = permit
        }
        applyItems(permit) { try $0.run() }
        if let failure { throw failure }
    }

    /// Runs a fetch or scan and sets the next one's deadline: twice this one's after a timeout that committed no page, up
    /// to an hour, and the standard one after a committed page, or once all is read. Anything else says nothing about
    /// the connection.
    private func fetch(within limit: Duration, _ body: () async throws -> Void) async throws {
        let before = vault.deviceAccess.serialized { sink.pages }
        isFetchingSlowly = limit > SyncTransportDeadline.standard
        do {
            try await body()
            (fetchFailure, hasFetched) = (nil, true)
        } catch {
            fetchFailure = error as? SyncTransportError ?? .other
        }
        isFetchingSlowly = false
        if fetchFailure == nil || vault.deviceAccess.serialized({ sink.pages }) > before {
            fetchLimit = SyncTransportDeadline.standard
        } else if fetchFailure == .timedOut {
            fetchLimit = min(max(fetchLimit, limit * 2), .seconds(3_600))
        }
        if let fetchFailure { throw fetchFailure }
    }

    /// After a statement of this Mac's own: what it removes is withdrawn at once, and nothing was fetched.
    private func applyDepartures(_ permit: SyncPermit) {
        applyItems(permit) {
            try $0.settleDepartures()
            return nil
        }
    }

    /// Reads the staged heads and runs the item pass, or a step of it, after a commit of the chain, on a Mac that is a
    /// member and still is one.
    private func applyItems(_ permit: SyncPermit, _ step: (SyncItemPass) throws -> SyncItemPass.Report?) {
        do {
            guard let pass, try vault.syncBinding()?.isMember == true else { return }
            let heads = SyncHeadPass(vault: vault, binding: bindingID, permit: permit, chain: pass, isComplete: completed != nil,
                                     budget: budget)
            let undecided = try heads.run()
            try heads.checkBranches()
            guard var report = try step(SyncItemPass(
                vault: vault, binding: bindingID, permit: permit, identity: identity, counters: counters, chain: pass,
                isFrozen: isFrozen, isComplete: completed != nil, budget: budget)) else { return }
            try heads.checkBranches()
            report.undecided += undecided
            if report.isProcessed { processedPages = vault.deviceAccess.serialized { sink.pages } }
            try noteMissing(pass, startsWaits: report.isApplied)
            if report.isApplied { try permit.checked { try vault.saveSyncDate(clock.now(), binding: bindingID) } }
            items = .success(report)
        } catch { items = .failure(error) }
        reported = items
    }

    /// Whatever has arrived ends its wait, and only an applied fetch starts one: what the members' heads list should be
    /// here by then.
    private func noteMissing(_ pass: SyncChainPass, startsWaits: Bool) throws {
        guard startsWaits || !missing.isEmpty else { return }
        let start = startsWaits ? clock.now() : nil, others = pass.chain.state.members.map(\.digest).filter { $0 != pass.update.admission }
        missing = try vault.syncMissingItems(listedBy: others).reduce(into: [:]) { missing, listed in
            for item in listed.value { missing[listed.key, default: [:]][item] = self.missing[listed.key]?[item] ?? start }
        }
    }

    private func load(_ row: SyncStagedRow) throws -> SyncStagedRecord { try vault.syncStagedRecord(row, binding: bindingID) }

    /// Computes the next pass outside the gate lock, and commits it only if `isAcceptable`: one for each window of the
    /// staged statements, which is one as a rule.
    private func follow(_ permit: SyncPermit, admission: SyncDigest, arriving: SyncFetchedRecord? = nil, opening own: SyncOwnEnvelope? = nil,
                        if isAcceptable: (SyncChainPass) -> Bool = { _ in true }) throws {
        var rows = try vault.syncChainRows(binding: bindingID), earlier: SyncChainPass?
        for window in try SyncChainPass.windows(rows, limit: budget, load: load, admission: admission, opening: own, after: pass,
                                                identity: identity) {
            if earlier != nil { rows = try vault.syncChainRows(binding: bindingID) }
            var next = try SyncChainPass(rows, window: window, load: load, admission: admission, arriving: arriving, opening: own,
                                         after: pass, identity: identity)
            guard isAcceptable(next) else { return }
            try permit.checked { try vault.updateSyncChain(next.update, binding: bindingID) }
            next.update.statements = []
            if let earlier { next.follow(earlier) }
            (pass, earlier) = (next, next)
            if next.update.ended != nil { break }
        }
        guard let appended = earlier?.update.appended else { return }
        for grant in grants { grant.complete(appended.body) }
        (grants, settled) = ([], appended)
    }

    // MARK: Appending

    /// Signs the draft and stores the exact bytes, before anything is sent.
    private func store(_ draft: SyncChainDraft, after state: SyncChainState?, as admission: SyncDigest, membershipKey: SymmetricKey,
                       _ grant: SyncSignatureGrant?, _ permit: SyncPermit) async throws {
        let append = try await draft.signed(in: libraryID, after: state, as: admission, membershipKey: membershipKey, at: clock.now(),
                                            identity: SyncSigningIdentity(base: identity, grant: grant))
        try permit.checked { try vault.storeSyncAppend(append, binding: bindingID) }
        grants = [grant].compactMap { $0 }
    }

    private func drop(_ permit: SyncPermit) throws {
        try permit.checked { try vault.storeSyncAppend(nil, binding: bindingID) }
        grants = []
    }

    /// Sends the stored append until the chain settles it. Each time it first asks where the tip is, because
    /// an earlier send may have succeeded without an answer. It signs nothing: a retry seals the same bytes
    /// anew under the tip's latest change tag. Nil if there is no append, if the chain moved and left it out,
    /// or if no live grant covers it (`finishAppend`).
    private func send(_ permit: SyncPermit, _ grant: SyncSignatureGrant?) async throws -> SyncStatement? {
        let rows = try vault.syncChainRows(binding: bindingID)
        guard let append = rows.append else { return nil }
        let statement = try SyncStatement(bytes: append.statement), isFound = statement.kind == .found
        let own = isFound ? try append.envelopes.map { SyncOwnEnvelope(try statement.envelopes(fromField: $0)[0]) } : nil
        let admission = isFound ? statement.digest : rows.binding.admission.flatMap(SyncDigest.init(rawValue:)) ?? .zero
        if let grant, grant.covers(statement), !grants.contains(where: { $0 === grant }) { grants.append(grant) }
        if !isFound, pass == nil {
            // After a relaunch, what is staged may already hold it, or this Mac's removal.
            try follow(permit, admission: admission)
            applyDepartures(permit)
            if pass?.update.appended != nil { return statement }
            if pass?.update.ended != nil { return nil }
        }
        let key = try pass.map { SyncKeys.membershipRecordKey(membershipKey: $0.keyring.membershipKey, libraryID: libraryID) }
            ?? SyncEnvelope(bytes: own?.bytes ?? Data()).open(identity: identity, purpose: .member, transcript: nil, libraryID: libraryID)
            .membershipRecordKey
        let needsGrant = SyncApprovedOperation(statement.body) != nil
        func maySend() -> Bool { !needsGrant || grants.contains { $0.covers(statement) } }
        func settle(_ systemFields: Data) throws -> SyncStatement {
            let record = SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: Int64(SyncLabel.formatVersion),
                                           epoch: 0, body: try statement.sealed(membershipRecordKey: key), envelopes: append.envelopes,
                                           enrollmentTag: append.enrollmentTag, systemFields: systemFields)
            try follow(permit, admission: admission, arriving: record, opening: own)
            applyDepartures(permit)
            guard pass?.update.appended != nil else { throw SyncCoordinatorError.forkOpen }
            return statement
        }
        for _ in 0..<Self.sendAttempts {
            let recovery = try append.recoveryEnvelope.map(SyncEnvelope.init(bytes:))
            let there = try await fetch([.tip, statement.recordName] + [recovery?.recoveryRecordName].compactMap { $0 }, permit)
            let tip = there[.tip], existing = there[statement.recordName], named = tip.flatMap { Self.named(by: $0, key, libraryID) }
            if named == .current(statement.digest) { return try settle(existing?.systemFields ?? Data()) }
            let isAllowed = maySend()
            if !isFound, !isAllowed || !isComplete || existing != nil || named != .current(statement.predecessor)
                || pass?.chain.tip.digest != statement.predecessor {
                try await read(permit)
                // The read may leave out what this Mac saved itself.
                if let existing, pass?.update.appended == nil, pass?.update.ended == nil {
                    try follow(permit, admission: admission, arriving: existing)
                    applyDepartures(permit)
                }
                if pass?.update.appended != nil { return statement }
                if pass?.update.ended != nil { return nil }
                guard maySend(), pass?.chain.tip.digest == statement.predecessor else {
                    try drop(permit)
                    return nil
                }
            }
            if isFound, !isAllowed { return nil }
            if named == .newer || pass?.needsNewerVersion == true
                || there.values.contains(where: { $0.formatVersion > Int64(SyncLabel.formatVersion) }) {
                throw SyncCoordinatorError.needsNewerVersion
            }
            if pass?.chain.stopsAtFork == true { throw SyncCoordinatorError.forkOpen }
            // The grant may end before the transport hands the batch over, so that is asked there again. It is
            // also done once the statement settles, which makes this permit stale: the engine retires, and the
            // next call builds one from the last committed state.
            let sending = try !needsGrant ? permit : permit.checked {
                try self.permit { [grants] in grants.contains { $0.covers(statement) } }
            }
            let outcomes = await transport.send(.statement(
                SyncOutboundRecord(name: statement.recordName, epoch: 0, body: try statement.sealed(membershipRecordKey: key),
                                   envelopes: append.envelopes, enrollmentTag: append.enrollmentTag, systemFields: existing?.systemFields),
                tip: SyncOutboundRecord(name: .tip, epoch: 0, body: try statement.tip.sealed(membershipRecordKey: key, libraryID: libraryID),
                                        systemFields: tip?.systemFields),
                recoveryEnvelope: recovery.map {
                    SyncOutboundRecord(name: $0.recoveryRecordName, epoch: 0, body: $0.bytes,
                                       systemFields: there[$0.recoveryRecordName]?.systemFields)
                }), permit: sending)
            noteSend(outcomes)
            if case .saved = outcomes[.tip], case .saved(let fields)? = outcomes[statement.recordName] { return try settle(fields) }
            // The batch is saved whole or not at all: the record at fault says why, and the others `other`.
            let causes = outcomes.values.filter { $0 != .failed(.other) }
            if causes.isEmpty { throw SyncTransportError.other }
            for case .failed(let error) in causes where error != .recordMissing {
                // Nothing was saved, and the same bytes never will be.
                if error == .tooLarge { try drop(permit) }
                throw error
            }
        }
        throw SyncCoordinatorError.tipKeepsMoving
    }

    private func noteSend(_ outcomes: [SyncRecordName: SyncSendOutcome]) {
        if outcomes.values.contains(.failed(.quotaExceeded)) {
            isOverQuota = true
        } else if outcomes.values.contains(where: { if case .saved = $0 { true } else { false } }) {
            isOverQuota = false
        }
    }

    /// Reads by name. Any read that fails ends completeness.
    private func fetch(_ names: [SyncRecordName], _ permit: SyncPermit) async throws -> [SyncRecordName: SyncFetchedRecord] {
        do {
            return try await transport.fetchRecords(named: names, zone: libraryID, permit: permit)
        } catch {
            completed = nil
            throw error
        }
    }

    /// The statement a tip record names, or `newer`; nil for a record that is no tip of this library.
    private static func named(by tip: SyncFetchedRecord, _ key: SymmetricKey, _ libraryID: SyncID) -> SyncOpened<SyncDigest>? {
        switch try? SyncStatement.Tip.open(record: tip.body ?? Data(), name: .tip, libraryID: libraryID, formatVersion: tip.formatVersion,
                                           epoch: tip.epoch, membershipRecordKey: key) {
        case .current(let tip): .current(tip.statementDigest)
        case .newer: .newer
        case nil: nil
        }
    }

    // MARK: One at a time

    /// Runs `body` once every operation that asked before it has ended, under the permit that stood when it
    /// asked: one that waited while the gate closed and opened again does not run.
    private func serialized<T: Sendable>(_ body: (SyncPermit) async throws -> T) async throws -> T {
        let permit = try permit()
        await turn()
        defer { passTurn() }
        try permit.checked {}
        return try await body(permit)
    }

    private func turn() async {
        if isBusy { await withCheckedContinuation { waiting.append($0) } }
        isBusy = true
    }

    private func passTurn() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}
