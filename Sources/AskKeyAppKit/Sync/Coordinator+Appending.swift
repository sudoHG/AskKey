import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The statements this Mac appends to the chain (credential-sync spec → Membership statements).
extension SyncCoordinator {
    private static let sendAttempts = 5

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
        try await serialized { (turn: borrowing Turn) in
            if let own = try self.vault.syncChainRows(binding: self.bindingID).binding.admission.flatMap(SyncDigest.init(rawValue:)) {
                try self.follow(turn, admission: own)
                if let chain = self.pass?.chain, chain.found.digest == own { return chain.found }
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            try await self.createZone(turn)
            if try self.vault.syncChainRows(binding: self.bindingID).append == nil {
                let draft = SyncChainDraft(body: .found(member), epochKeys: [1: SymmetricKey(size: .bits256)])
                try await self.store(draft, after: nil, as: .zero, membershipKey: SymmetricKey(size: .bits256), grant, turn)
            }
            guard let statement = try await self.send(turn, grant) else { throw DeviceIdentityError.authenticationCancelled }
            self.settled = nil
            return statement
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
    /// It does not wait for the upload of an item, nor for a fetch that was given longer than the standard deadline
    /// (`makeRoom`). While CloudKit or the network asks for a wait, it says so at once and tries nothing.
    @discardableResult
    func append(approvedBy grant: SyncSignatureGrant? = nil,
                _ draft: @escaping @Sendable (SyncChainPass) throws -> SyncChainDraft?) async throws -> SyncStatement {
        makeRoom(for: .statement, readsItself: true)
        return try await serialized { try await self.append($0, approvedBy: grant, draft) }
    }

    /// The same as a step of an operation that has the turn.
    @discardableResult
    func append(_ turn: borrowing Turn, approvedBy grant: SyncSignatureGrant? = nil,
                _ draft: (SyncChainPass) throws -> SyncChainDraft?) async throws -> SyncStatement {
        // A Remove that was interrupted is signed again if the chain has moved, and not lost to this one.
        try await resumeRemoval(turn)
        try await send(turn, grant)
        return try await appendNext(turn, approvedBy: grant, draft)
    }

    /// The same once what was stored is finished, or is to be replaced.
    @discardableResult
    func appendNext(_ turn: borrowing Turn, approvedBy grant: SyncSignatureGrant? = nil,
                    _ draft: (SyncChainPass) throws -> SyncChainDraft?) async throws -> SyncStatement {
        try await read(turn)
        let untold = settled
        for _ in 0..<Self.sendAttempts {
            if pass?.needsNewerVersion == true { throw SyncCoordinatorError.needsNewerVersion }
            guard let pass, pass.update.ended == nil, let derived = try draft(pass) else {
                throw SyncCoordinatorError.changeNoLongerApplies
            }
            if pass.chain.stopsAtFork { throw SyncCoordinatorError.forkOpen }
            try await store(derived, after: pass.chain.state, as: pass.update.admission,
                            membershipKey: pass.keyring.membershipKey, grant, turn)
            if let statement = try await send(turn, grant, isNew: true) {
                settled = untold
                return statement
            }
        }
        throw SyncCoordinatorError.tipKeepsMoving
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
    ///
    /// With a statement stored, it does not wait for an upload or a slow fetch, like a new append (`makeRoom`). With none
    /// it has nothing to send, so it ends nothing.
    func finishAppend(approvedBy grant: SyncSignatureGrant? = nil) async throws -> SyncStatement? {
        if (try? vault.syncChainRows(binding: bindingID))?.append != nil { makeRoom(for: .statement, readsItself: true) }
        return try await serialized { try await self.finishAppend($0, approvedBy: grant) }
    }

    /// The same as a step of an operation that has the turn.
    @discardableResult
    func finishAppend(_ turn: borrowing Turn, approvedBy grant: SyncSignatureGrant? = nil) async throws -> SyncStatement? {
        let statement = try await send(turn, grant) ?? settled
        if let statement { grant?.complete(statement.body) }
        settled = nil
        return statement
    }

    /// The statement stored and not settled, and whether the person was told that it failed.
    var storedAppend: (statement: SyncStatement, isGivenUp: Bool)? {
        get throws {
            guard let append = try vault.syncChainRows(binding: bindingID).append else { return nil }
            return (try SyncStatement(bytes: append.statement), append.isGivenUp == true)
        }
    }

    /// Signs the draft and stores the exact bytes, before anything is sent.
    private func store(_ draft: SyncChainDraft, after state: SyncChainState?, as admission: SyncDigest, membershipKey: SymmetricKey,
                       _ grant: SyncSignatureGrant?, _ turn: borrowing Turn) async throws {
        let append = try await draft.signed(in: libraryID, after: state, as: admission, membershipKey: membershipKey, at: clock.now(),
                                            identity: signer(grant))
        try turn.checked { try vault.storeSyncAppend(append, binding: bindingID) }
        grants = [grant].compactMap { $0 }
    }

    func drop(_ turn: borrowing Turn) throws {
        try turn.checked { try vault.storeSyncAppend(nil, binding: bindingID) }
        grants = []
    }

    /// Lets go of a stored append that did not get through while another statement took its place, once the server has
    /// `answered` that it is not there: it never fits the chain again. This is for those that no flow comes back for, and that
    /// would stay and be asked for by name with every fetch: a Rotate, because another one is derived when one is due; a
    /// Remove that has failed, or whose target is gone; and a Leave Sync, or a statement that sets or removes the recovery
    /// key, once its flow has ended with its grant. Any other append is its own flow's to end, with its grant (`finishAppend`).
    func dropOvertakenAppend(_ turn: borrowing Turn, answered: [SyncRecordName: SyncFetchedRecord]) throws {
        guard let pass, pass.update.ended == nil, let own = pass.unsettledAppend, own.predecessor != pass.chain.tip.digest,
              answered[own.recordName] == nil else { return }
        switch own.body {
        case .rotate: break
        case .recovery, .remove(_, _, _, _, .replace), .leave(.leaveSync, _):
            guard !grants.contains(where: { $0.covers(own) }) else { return }
        case .remove(let target, _, _, _, _):
            guard try storedAppend?.isGivenUp == true || !pass.chain.state.isMember(target) else { return }
        case .found, .add, .leave: return
        }
        try drop(turn)
    }

    /// Sends the stored append until the chain settles it. Each time it first asks where the tip is, because
    /// an earlier send may have succeeded without an answer. It signs nothing: a retry seals the same bytes
    /// anew under the tip's latest change tag. Nil if there is no append, if the chain moved and left it out,
    /// or if no live grant covers it (`finishAppend`). A Remove without one is not sent once the person was told that it
    /// failed, and until then the chain that moved leaves it stored, for the one that takes its place (`remove`). `isNew`: its
    /// draft was judged on the chain that it follows. One that was stored before is judged again.
    @discardableResult
    func send(_ turn: borrowing Turn, _ grant: SyncSignatureGrant?, isNew: Bool = false) async throws -> SyncStatement? {
        let rows = try vault.syncChainRows(binding: bindingID)
        guard let append = rows.append else { return nil }
        let statement = try SyncStatement(bytes: append.statement), isFound = statement.kind == .found
        let own = isFound ? try append.envelopes.map { SyncOwnEnvelope(try statement.envelopes(fromField: $0)[0]) } : nil
        let admission = isFound ? statement.digest : rows.binding.admission.flatMap(SyncDigest.init(rawValue:)) ?? .zero
        if let grant, grant.covers(statement), !grants.contains(where: { $0 === grant }) { grants.append(grant) }
        if !isFound, pass == nil {
            // After a relaunch, what is staged may already hold it, or this Mac's removal.
            try follow(turn, admission: admission)
            applyDepartures(turn)
            if pass?.update.appended != nil { return statement }
            if pass?.update.ended != nil { return nil }
        }
        let key = try pass.map { SyncKeys.membershipRecordKey(membershipKey: $0.keyring.membershipKey, libraryID: libraryID) }
            ?? SyncEnvelope(bytes: own?.bytes ?? Data()).open(identity: signer(), purpose: .member, transcript: nil, libraryID: libraryID)
            .membershipRecordKey
        let needsGrant = SyncApprovedOperation(statement.body) != nil
        func maySend() -> Bool { append.isGivenUp != true && (!needsGrant || grants.contains { $0.covers(statement) }) }
        func settle(_ systemFields: Data) throws -> SyncStatement {
            let record = SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: Int64(SyncLabel.formatVersion),
                                           epoch: 0, body: try statement.sealed(membershipRecordKey: key), envelopes: append.envelopes,
                                           enrollmentTag: append.enrollmentTag, systemFields: systemFields)
            try follow(turn, admission: admission, arriving: record, opening: own)
            applyDepartures(turn)
            guard pass?.update.appended != nil else { throw SyncCoordinatorError.forkOpen }
            return statement
        }
        for _ in 0..<Self.sendAttempts {
            let recovery = try append.recoveryEnvelope.map(SyncEnvelope.init(bytes:))
            let there = try await fetch([.tip, statement.recordName] + [recovery?.recoveryRecordName].compactMap { $0 }, turn)
            let tip = there[.tip], existing = there[statement.recordName], named = tip.flatMap { Self.named(by: $0, key, libraryID) }
            if named == .current(statement.digest) {
                let settled = try settle(existing?.systemFields ?? Data())
                // The tip outlived them. Whether or not that can be noted, the statement is on the chain.
                for name in [statement.recordName, recovery?.recoveryRecordName].compactMap({ $0 }) where there[name] == nil {
                    try? turn.checked { try vault.noteSyncMemberRecord(name, .missing, binding: bindingID) }
                }
                return settled
            }
            let isAllowed = maySend()
            if !isFound, !isAllowed || !isComplete || existing != nil || named != .current(statement.predecessor)
                || pass?.chain.tip.digest != statement.predecessor {
                try await read(turn)
                if pass?.update.appended != nil { return statement }
                // A read leaves out what this Mac saved itself. If the tip names a statement that it let go of, and that has
                // arrived since, this one would be another one after the same.
                if let pass, pass.update.ended == nil, case .current(let digest)? = named, pass.chain.branch(of: digest) == nil,
                   let late = try await fetch([.statement(digest)], turn)[.statement(digest)] {
                    try turn.checked { try vault.replaceSyncStage([], with: [late], binding: bindingID) }
                    try follow(turn, admission: admission)
                    applyStaged(turn)
                }
                if pass?.update.ended != nil { return nil }
                guard maySend(), pass?.chain.tip.digest == statement.predecessor else {
                    if statement.kind != .remove || needsGrant || !maySend() { try drop(turn) }
                    return nil
                }
            }
            if isFound, !isAllowed { return nil }
            if named == .newer || pass?.needsNewerVersion == true
                || there.values.contains(where: { $0.formatVersion > Int64(SyncLabel.formatVersion) }) {
                throw SyncCoordinatorError.needsNewerVersion
            }
            if pass?.chain.stopsAtFork == true { throw SyncCoordinatorError.forkOpen }
            if !isNew, case .recovery = statement.body, let refusal = try pass?.recoveryKeyRefusal(in: vault) { throw refusal }
            // The grant may end before the transport hands the batch over, so that is asked there again. It is
            // also done once the statement settles, which makes this permit stale: the engine retires, and the
            // next call builds one from the last committed state.
            var isCovered: (@Sendable () -> Bool)?
            if needsGrant { isCovered = { [grants] in grants.contains { $0.covers(statement) } } }
            let outcomes = try await deliver(.statement(
                SyncOutboundRecord(name: statement.recordName, epoch: 0, body: try statement.sealed(membershipRecordKey: key),
                                   envelopes: append.envelopes, enrollmentTag: append.enrollmentTag, systemFields: existing?.systemFields),
                tip: SyncOutboundRecord(name: .tip, epoch: 0, body: try statement.tip.sealed(membershipRecordKey: key, libraryID: libraryID),
                                        systemFields: tip?.systemFields),
                recoveryEnvelope: recovery.map {
                    SyncOutboundRecord(name: $0.recoveryRecordName, epoch: 0, body: $0.bytes,
                                       systemFields: there[$0.recoveryRecordName]?.systemFields)
                }), turn, while: isCovered)
            noteSend(outcomes)
            if case .saved = outcomes[.tip], case .saved(let fields)? = outcomes[statement.recordName] { return try settle(fields) }
            // The batch is saved whole or not at all: the record at fault says why, and the others `other`.
            let causes = outcomes.values.filter { $0 != .failed(.other) }
            if causes.isEmpty { throw SyncTransportError.other }
            for case .failed(let error) in causes where error != .recordMissing {
                // Nothing was saved, and the same bytes never will be.
                if error == .tooLarge { try drop(turn) }
                throw error
            }
        }
        throw SyncCoordinatorError.tipKeepsMoving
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
}
