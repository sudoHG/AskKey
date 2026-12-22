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
}

/// Credential sync with one library (credential-sync spec → Transport seam, Membership statements): it
/// reads the zone into `sync_inbound`, follows the chain, and appends to it. It is created only once
/// `Vault.beginSyncBinding` has started a binding, and works for that binding alone.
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
    private var bindingID: Data { sink.binding }

    /// The chain as last followed; nil until this Mac's own Found or Add is on it.
    private(set) var pass: SyncChainPass?
    private var completed: SyncPermit?
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Nil unless a binding stands and `backend` has a sync transport. `identity` is this Mac's own, not
    /// the one wrapped for phone pairing; its approval key is reached only through a grant.
    init?(vault: Vault, backend: any DeviceServicesBackend, identity: any DeviceIdentity) throws {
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
        // Called under the gate lock, never inside a storage transaction.
        vault.deviceAccess.onSyncTrafficStop { transport.cancelAll() }
    }

    /// Every page up to the server's current state is staged, and nothing has ended since. Any failed
    /// read clears it until the next complete one.
    var isComplete: Bool { (try? completed?.checked { true }) == true }

    /// Cancels what is running, and returns once it has ended. Nothing runs afterwards. Stop one
    /// coordinator before creating the next.
    func stop() async {
        vault.deviceAccess.serialized { sink.isStopped = true }
        vault.deviceAccess.onSyncTrafficStop(nil)
        transport.cancelAll()
        await serialized {}
    }

    /// Reads what changed and follows the chain: a member through the engine, a Mac that is founding or
    /// joining by a scan. An incomplete read throws why, after following what it staged. A read that finds
    /// this Mac's own departure ends the binding, which `pass` then shows.
    func refresh() async throws {
        try await serialized { try await self.read(self.permit()) }
    }

    /// Creates the zone and appends this Mac's Found. Called again after a failure, or after a relaunch, it
    /// sends the Found it stored and signs nothing.
    @discardableResult
    func found(_ member: SyncStatement.Member, approvedBy grant: SyncSignatureGrant) async throws -> SyncStatement {
        try await serialized {
            let permit = try self.permit()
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
            guard let statement = try await self.send(permit) else { throw SyncCoordinatorError.changeNoLongerApplies }
            grant.complete(statement.body)
            return statement
        }
    }

    /// Follows the library from this Mac's Add, by a complete scan. False while the Add is not there.
    /// `transcript` is the enrollment's `T`, and `memberCard` the card of the Mac that adds this one.
    func join(transcript: SyncDigest, addedBy memberCard: DeviceCard) async throws -> Bool {
        try await serialized {
            let permit = try self.permit()
            try await self.read(permit)
            if self.pass != nil { return true }
            let rows = try self.vault.syncChainRows(binding: self.bindingID)
            let tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
            for record in rows.staged.compactMap(\.record) where record.enrollmentTag == tag.rawValue {
                // `u8(count) ‖ var(envelope) * count`, and an Add issues exactly one.
                guard let field = record.envelopes, field.first == 1, let envelope = try? SyncEnvelope(bytes: field.dropFirst(5)),
                      let opened = try? envelope.open(identity: self.identity, purpose: .member, transcript: transcript,
                                                      libraryID: self.libraryID),
                      let name = record.recordName, let body = record.body,
                      case .current(let add)? = try? SyncStatement.open(
                          record: body, name: name, libraryID: self.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                          enrollmentTag: record.enrollmentTag, membershipRecordKey: opened.membershipRecordKey),
                      add.body.admitted?.card == self.identity.frozenCard,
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
    /// A stored append is finished first; a caller that tries a change again asks `finishAppend` before,
    /// which says whether that made it. Then the chain is read to its end and the draft signed after
    /// it, with `grant` where the type needs an approval signature. If another statement takes the place,
    /// `draft` is asked again with the new chain and signed anew; it returns nil if the change no longer
    /// applies. When this throws after signing, the statement stays stored, because it may have reached
    /// the server: `finishAppend` settles it.
    @discardableResult
    func append(approvedBy grant: SyncSignatureGrant? = nil,
                _ draft: @escaping @Sendable (SyncChainPass) throws -> SyncChainDraft?) async throws -> SyncStatement {
        try await serialized {
            let permit = try self.permit()
            if let earlier = try await self.send(permit) { grant?.complete(earlier.body) }
            try await self.read(permit)
            for _ in 0..<Self.sendAttempts {
                guard let pass = self.pass, pass.update.ended == nil, let derived = try draft(pass) else {
                    throw SyncCoordinatorError.changeNoLongerApplies
                }
                if pass.chain.stopsAtFork { throw SyncCoordinatorError.forkOpen }
                try await self.store(derived, after: pass.chain.state, as: pass.update.admission,
                                     membershipKey: pass.keyring.membershipKey, grant, permit)
                if let statement = try await self.send(permit) {
                    grant?.complete(statement.body)
                    return statement
                }
            }
            throw SyncCoordinatorError.tipKeepsMoving
        }
    }

    /// Settles an append that an earlier call, or an earlier run of the App, stored. Returns it once it is
    /// on the chain, or nil if there is none, or if the chain went on without it and dropped it. Signs
    /// nothing.
    func finishAppend() async throws -> SyncStatement? {
        try await serialized { try await self.send(self.permit()) }
    }

    // MARK: Reading

    /// `sync_inbound` and the transport state, each written in a transaction of its own.
    private final class Sink: SyncInboundSink, @unchecked Sendable {
        let vault: Vault
        let binding: Data
        /// Under the gate lock.
        var isStopped = false

        init(vault: Vault, binding: Data) { (self.vault, self.binding) = (vault, binding) }

        func stage(_ page: SyncInboundPage) throws { try vault.stageSyncPage(page, binding: binding) }
        func saveTransportState(_ state: Data) throws { try vault.saveSyncTransportState(state, binding: binding) }
    }

    private func permit() throws -> SyncPermit {
        do {
            let send = try vault.deviceAccess.permit { [sink] in
                try !sink.isStopped && sink.vault.isSyncBindingLive(sink.binding)
            }
            return SyncPermit(send, libraryID: libraryID, userRecordName: userRecordName)
        } catch { throw SyncTransportError.stalePermit }
    }

    private func read(_ permit: SyncPermit) async throws {
        completed = nil
        var failure: (any Error)?
        do {
            if try vault.syncBinding()?.isMember == true {
                try await transport.fetch(zone: libraryID, permit: permit, sink: sink)
            } else {
                try permit.checked { try vault.clearSyncStage(binding: bindingID) }
                try await transport.scanZone(zone: libraryID, permit: permit.accountPermit, sink: sink)
            }
        } catch { failure = error }
        if let own = try vault.syncBinding()?.admission.flatMap(SyncDigest.init(rawValue:)) {
            do { try follow(permit, admission: own) } catch { throw failure ?? error }
        }
        if let failure { throw failure }
        if pass?.update.ended != nil { return }
        // The binding may have ended after the last page was staged, which the transport does not notice.
        try permit.checked {}
        completed = permit
    }

    /// Computes the next pass outside the gate lock, and commits it only if `isAcceptable`.
    private func follow(_ permit: SyncPermit, admission: SyncDigest, arriving: SyncFetchedRecord? = nil, opening own: SyncOwnEnvelope? = nil,
                        if isAcceptable: (SyncChainPass) -> Bool = { _ in true }) throws {
        var next = try SyncChainPass(vault.syncChainRows(binding: bindingID), admission: admission, arriving: arriving, opening: own,
                                     after: pass, identity: identity)
        guard isAcceptable(next) else { return }
        try permit.checked { try vault.updateSyncChain(next.update, binding: bindingID) }
        next.update.statements = []
        pass = next
    }

    // MARK: Appending

    /// Signs the draft and stores the exact bytes, before anything is sent.
    private func store(_ draft: SyncChainDraft, after state: SyncChainState?, as admission: SyncDigest, membershipKey: SymmetricKey,
                       _ grant: SyncSignatureGrant?, _ permit: SyncPermit) async throws {
        let append = try await draft.signed(in: libraryID, after: state, as: admission, membershipKey: membershipKey, at: clock.now(),
                                            identity: SyncSigningIdentity(base: identity, grant: grant))
        try permit.checked { try vault.storeSyncAppend(append, binding: bindingID) }
    }

    /// Sends the stored append until the chain settles it. Each time it first asks where the tip is, because
    /// an earlier send may have succeeded without an answer. It signs nothing: a retry seals the same bytes
    /// anew under the tip's latest change tag. Nil if there is no append, or if the chain moved and left it out.
    private func send(_ permit: SyncPermit) async throws -> SyncStatement? {
        let rows = try vault.syncChainRows(binding: bindingID)
        guard let append = rows.append else { return nil }
        let statement = try SyncStatement(bytes: append.statement), isFound = statement.kind == .found
        let own = isFound ? try append.envelopes.map { SyncOwnEnvelope(try statement.envelopes(fromField: $0)[0]) } : nil
        let admission = isFound ? statement.digest : rows.binding.admission.flatMap(SyncDigest.init(rawValue:)) ?? .zero
        if !isFound, pass == nil { try follow(permit, admission: admission) }
        let key = try pass.map { SyncKeys.membershipRecordKey(membershipKey: $0.keyring.membershipKey, libraryID: libraryID) }
            ?? SyncEnvelope(bytes: own?.bytes ?? Data()).open(identity: identity, purpose: .member, transcript: nil, libraryID: libraryID)
            .membershipRecordKey
        func settle(_ systemFields: Data) throws -> SyncStatement {
            let record = SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: Int64(SyncLabel.formatVersion),
                                           epoch: 0, body: try statement.sealed(membershipRecordKey: key), envelopes: append.envelopes,
                                           enrollmentTag: append.enrollmentTag, systemFields: systemFields)
            try follow(permit, admission: admission, arriving: record, opening: own)
            guard pass?.update.appended == true else { throw SyncCoordinatorError.forkOpen }
            return statement
        }
        for _ in 0..<Self.sendAttempts {
            let recovery = try append.recoveryEnvelope.map(SyncEnvelope.init(bytes:))
            let names = [.tip, statement.recordName] + [recovery?.recoveryRecordName].compactMap { $0 }
            let there = try await transport.fetchRecords(named: names, zone: libraryID, permit: permit)
            let tip = there[.tip], existing = there[statement.recordName], named = tip.flatMap { Self.named(by: $0, key, libraryID) }
            if named == statement.digest { return try settle(existing?.systemFields ?? Data()) }
            if !isFound, named != statement.predecessor || existing != nil {
                try await read(permit)
                if pass?.update.appended == true { return statement }
                if pass?.update.ended != nil { return nil }
                guard let chain = pass?.chain, chain.tip.digest == statement.predecessor else {
                    try permit.checked { try vault.storeSyncAppend(nil, binding: bindingID) }
                    return nil
                }
                if chain.stopsAtFork { throw SyncCoordinatorError.forkOpen }
            }
            let outcomes = await transport.send(.statement(
                SyncOutboundRecord(name: statement.recordName, epoch: 0, body: try statement.sealed(membershipRecordKey: key),
                                   envelopes: append.envelopes, enrollmentTag: append.enrollmentTag, systemFields: existing?.systemFields),
                tip: SyncOutboundRecord(name: .tip, epoch: 0, body: try statement.tip.sealed(membershipRecordKey: key, libraryID: libraryID),
                                        systemFields: tip?.systemFields),
                recoveryEnvelope: recovery.map {
                    SyncOutboundRecord(name: $0.recoveryRecordName, epoch: 0, body: $0.bytes,
                                       systemFields: there[$0.recoveryRecordName]?.systemFields)
                }), permit: permit)
            if case .saved = outcomes[.tip], case .saved(let fields)? = outcomes[statement.recordName] { return try settle(fields) }
            // The batch is saved whole or not at all: the record at fault says why, and the others `other`.
            let causes = outcomes.values.filter { $0 != .failed(.other) }
            if causes.isEmpty { throw SyncTransportError.other }
            for case .failed(let error) in causes where error != .recordMissing { throw error }
        }
        throw SyncCoordinatorError.tipKeepsMoving
    }

    /// The statement a tip record names; nil for a record that is no tip of this library.
    private static func named(by tip: SyncFetchedRecord, _ key: SymmetricKey, _ libraryID: SyncID) -> SyncDigest? {
        guard let body = tip.body, case .current(let tip)? = try? SyncStatement.Tip.open(
            record: body, name: .tip, libraryID: libraryID, formatVersion: tip.formatVersion, epoch: tip.epoch,
            membershipRecordKey: key) else { return nil }
        return tip.statementDigest
    }

    // MARK: One at a time

    /// Runs `body` once every operation that asked before it has ended.
    private func serialized<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        if isBusy { await withCheckedContinuation { waiting.append($0) } }
        isBusy = true
        defer {
            if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
        }
        return try await body()
    }
}
