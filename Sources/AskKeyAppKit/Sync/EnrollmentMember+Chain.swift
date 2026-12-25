import AskKeyDevices
import AskKeyVault
import Foundation

/// Why a member adds no Mac now, or not this one.
package enum SyncAddRefusal: Error, Equatable, Sendable {
    /// Another member runs a newer version of the App.
    case needsNewerVersion
    /// The person has to choose a branch first.
    case forkOpen
    /// Another member's head speaks against this Mac's chain (credential-sync spec → Freeze and branch choice).
    case frozen
    /// The Rotate that a Leave waits for comes first. The members append it by themselves.
    case leavePending
    /// Eight members.
    case full
    /// The Mac is one already.
    case alreadyMember
    /// This Mac waits for the key of an epoch that is in use, and the new one would never get it.
    case keyMissing
    /// The person has cancelled, or the last hour before the deadline has begun.
    case tooLate
}

/// A Mac that the member has added.
package struct SyncAddedMac: Equatable, Sendable {
    let name: String
    /// What a Remove names.
    let admission: SyncDigest
    /// The person had cancelled, or the last hour had begun, before this Mac knew that the Add is there. It undoes nothing, so
    /// a Remove is offered.
    let offersRemoval: Bool
}

/// The member's Add (credential-sync spec → Enrollment pairing → After kind 3). Whether it is on the chain is read off the
/// chain, by the enrollment's tag, whatever the call that sent it returned or threw: another call may have been told, an
/// answer may have been lost, and a fetch may have brought it.
extension SyncCoordinator {
    enum AddStep: Equatable, Sendable {
        /// It is on the chain, and the enrollment has ended.
        case added(SyncAddedMac)
        case refused(SyncAddRefusal)
        /// Nothing speaks against it.
        case ready
        /// The enrollment has ended.
        case gone

        var hasEnded: Bool {
            switch self {
            case .added, .gone: true
            case .refused, .ready: false
            }
        }
    }

    /// Says why this Mac adds no other one now, or not the one with `card`; nil if it can. `reads` first what is new.
    func refusalToAdd(_ card: DeviceCard? = nil, reads: Bool) async throws -> SyncAddRefusal? {
        if reads { makeRoom(for: .statement, readsItself: true) }
        return try await serialized { (turn: borrowing Turn) in
            if reads { try await self.read(turn) }
            return try self.pass.flatMap { try self.refusal($0, adding: card) }
        }
    }

    /// Where the enrollment `transcript` stands, by what this Mac knows, or after a read.
    func reviewAdd(_ transcript: SyncDigest, reads: Bool) async throws -> AddStep {
        if reads { makeRoom(for: .statement, readsItself: true) }
        return try await serialized { (turn: borrowing Turn) in
            if reads { try await self.read(turn) }
            return try self.review(transcript, turn)
        }
    }

    /// Appends the enrollment's Add, unless it is there or something speaks against it. One that an earlier call has stored is
    /// sent again as it is, and only while nothing does.
    func add(_ transcript: SyncDigest, approvedBy grant: SyncSignatureGrant) async throws -> AddStep {
        makeRoom(for: .statement, readsItself: true)
        return try await serialized { (turn: borrowing Turn) in
            if try self.storedAdd(transcript) != nil { try await self.read(turn) }
            let step = try self.review(transcript, turn)
            guard step == .ready else { return step }
            do {
                try await self.append(turn, approvedBy: grant) { try self.draftAdd(transcript, after: $0) }
            } catch {
                // It may be there all the same.
                let step = try self.review(transcript, turn)
                if step == .ready { throw error }
                return step
            }
            return try self.review(transcript, turn)
        }
    }

    /// Ends the enrollment without another try: the person has cancelled, or its time is over. Only a read of everything says
    /// that the Add is not there, so without one this throws, and the enrollment stays. What was signed goes with it.
    func endAdd(_ transcript: SyncDigest) async throws -> AddStep {
        makeRoom(for: .statement, readsItself: true)
        return try await serialized { (turn: borrowing Turn) in
            let known = try self.review(transcript, turn)
            if known.hasEnded { return known }
            try await self.read(turn)
            let step = try self.review(transcript, turn)
            if step.hasEnded { return step }
            let isSigned = try self.storedAdd(transcript) != nil
            switch step {
            // The Add may be among the statements that this Mac does not follow.
            case .refused(.needsNewerVersion), .refused(.forkOpen): return step
            // Another member's head speaks of a chain that this Mac does not see, and an Add that was signed may be on it.
            case .refused(.frozen) where isSigned: return step
            default: break
            }
            if isSigned { try self.drop(turn) }
            while let enrollment = try self.vault.syncEnrollment(), enrollment.transcript == transcript {
                try self.end(enrollment, turn)
            }
            return .gone
        }
    }

    private func review(_ transcript: SyncDigest, _ turn: borrowing Turn) throws -> AddStep {
        while let enrollment = try vault.syncEnrollment(), enrollment.transcript == transcript, case .appending(let stored) = enrollment.state {
            guard let pass else { return .ready }
            guard let add = pass.add(tagged: enrollment.enrollmentTag) else {
                if let refusal = try refusal(pass, adding: enrollment.joinerCard) { return .refused(refusal) }
                return stored.isClosed || enrollment.isInLastHour(at: clock.now()) ? .refused(.tooLate) : .ready
            }
            guard try end(enrollment, turn, added: add.digest) else { continue }
            // Told here, so to nobody else (`finishAppend`).
            if settled?.digest == add.digest { settled = nil }
            return .added(SyncAddedMac(name: enrollment.joinerName, admission: add.digest, offersRemoval: stored.isClosed))
        }
        return .gone
    }

    /// False if a cancel has closed it since it was read.
    @discardableResult
    private func end(_ enrollment: SyncEnrollment, _ turn: borrowing Turn, added: SyncDigest? = nil) throws -> Bool {
        do {
            try turn.checked { try vault.endSyncEnrollment(enrollment.transcript, from: enrollment.state, added: added) }
            return true
        } catch is SyncEnrollmentChanged { return false }
    }

    /// Judged on the chain that the Add will follow, each time it is signed.
    private func draftAdd(_ transcript: SyncDigest, after pass: SyncChainPass) throws -> SyncChainDraft? {
        guard let enrollment = try vault.syncEnrollment(), enrollment.transcript == transcript,
              case .appending(let stored) = enrollment.state, pass.add(tagged: enrollment.enrollmentTag) == nil else { return nil }
        if let refusal = try refusal(pass, adding: enrollment.joinerCard) { throw refusal }
        guard !stored.isClosed, !enrollment.isInLastHour(at: clock.now()) else { throw SyncAddRefusal.tooLate }
        let used = try pass.epochsInUse(in: vault).suffix(SyncEnvelope.maximumEpochCount)
        let member = SyncStatement.Member(card: enrollment.joinerCard, headID: stored.headID, displayName: enrollment.joinerName)
        return SyncChainDraft(body: .add(member, enrollmentTag: enrollment.enrollmentTag, enrollerHeadCounter: try counters.next()),
                              epochKeys: pass.keyring.epochKeys.filter { used.contains($0.key) }, transcript: transcript)
    }

    private func refusal(_ pass: SyncChainPass, adding card: DeviceCard?) throws -> SyncAddRefusal? {
        if pass.needsNewerVersion { return .needsNewerVersion }
        if pass.chain.hasOpenFork { return .forkOpen }
        if isFrozen || !pass.evidence.isEmpty { return .frozen }
        let state = pass.chain.state
        if !state.pendingLeaves.isEmpty { return .leavePending }
        if let card, state.members.contains(where: { $0.card.deviceID == card.deviceID }) { return .alreadyMember }
        if state.members.count >= SyncChainState.memberLimit { return .full }
        let used = try pass.epochsInUse(in: vault).suffix(SyncEnvelope.maximumEpochCount)
        return used.allSatisfy { pass.keyring.epochKeys[$0] != nil } ? nil : .keyMissing
    }

    /// The enrollment's Add while it is signed and not known to be on the chain.
    private func storedAdd(_ transcript: SyncDigest) throws -> SyncStatement? {
        guard let append = try vault.syncChainRows(binding: bindingID).append else { return nil }
        let stored = try SyncStatement(bytes: append.statement), tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
        guard case .add(_, let named, _) = stored.body, named == tag else { return nil }
        return stored
    }
}

private extension SyncChainPass {
    /// This Mac's Add with that tag.
    func add(tagged tag: SyncDigest) -> SyncStatement? {
        chain.path.first { statement in
            guard statement.signer == update.admission, case .add(_, let named, _) = statement.body else { return false }
            return named == tag
        }
    }
}
