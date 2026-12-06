import Foundation

/// What became of one fetched message in a poll (ADR 0013 → Change tokens).
public enum InboxMessageOutcome: Hashable, Sendable {
    /// Its effect is committed; it was deleted.
    case processed
    /// Refused for good; it was deleted.
    case refused(DeviceMessageRefusal)
    /// Kept for a retry within an open pairing session, such as a
    /// confirmation that arrived before the reveal. Not a failure; it is
    /// refused and deleted once the session ends.
    case keptForSession
    /// It failed to process and will be fetched again; the third failure
    /// refuses it.
    case failed
}

/// A summary of one inbox poll, without message content.
public struct InboxReport: Hashable, Sendable {
    /// Messages whose effect is committed; they were deleted.
    public var processed = 0
    /// Early messages from a pairing session's peer, kept for a retry.
    public var held = 0
    /// Messages that failed to process and will be fetched again.
    public var failed = 0
    /// Refused messages, which were deleted. Log them without content.
    public var refusals: [DeviceMessageRefusal] = []
    /// Each fetched message's last outcome in this poll, by record name.
    public var outcomes: [String: InboxMessageOutcome] = [:]
    /// Device traffic closed before the first fetch, so nothing was fetched.
    public var gateClosedBeforeFetch = false
    /// What became of each owed unpair notice this poll tried again. Log them; they name no peer.
    public var unpairNotices: [UnpairNoticeEvent] = []
    /// The removed pairings whose owed unpair notice went out in this poll.
    public var sentUnpairNotices: Set<PairingID> = []
    public init() {}
}

/// Processed message IDs, kept in memory until their messages expire.
struct ProcessedMessageIDs {
    private var expiries: [MessageID: Date] = [:]

    func contains(_ id: MessageID) -> Bool { expiries[id] != nil }

    mutating func insert(_ id: MessageID, until expiry: Date) {
        expiries[id] = max(expiries[id] ?? expiry, expiry)
    }

    mutating func prune(now: Date) {
        expiries = expiries.filter { $0.value > now }
    }
}

private extension InboxReport {
    mutating func recordBusy(_ name: String) {
        failed += 1
        outcomes[name] = .failed
    }
}

extension DeviceMessenger {
    enum Outcome {
        case processed
        /// `authenticated` tells whether the sender's signature verified.
        case refused(DeviceMessageRefusal, authenticated: Bool)
        case held
        /// The same message ID is being handled by another fetch right now.
        /// It is not deleted and does not count as a failure.
        case busy
    }

    static let failureLimit = 3

    /// Fetches the inbox since `inboxToken`, page by page, and processes
    /// every message. Processed and refused messages are deleted. The token
    /// advances only past pages whose messages, and every earlier page's,
    /// were all processed or refused: a held or failed message keeps the old
    /// token, so a later poll fetches it again, and a message that fails
    /// three times is refused. Held messages are retried as later pages
    /// arrive. The report gives each fetched message's outcome: processed,
    /// refused, kept for an open pairing session, or failed; only failures
    /// count toward the three. An expired token leads to one full fetch
    /// from no token. A poll that starts while another is running returns
    /// an empty report. Throws `DeviceIdentityError` when this device's own
    /// key no longer works, and transport errors.
    public func poll(permit caller: DeviceSendPermit? = nil) async throws -> InboxReport {
        guard !isPolling else { return InboxReport() }
        guard let permit = try? upgradeAccess.inboxPermit(for: caller) else { return gateClosedReport() }
        isPolling = true
        defer { isPolling = false }
        // The inbox can fetch while due retries are being sealed and journaled.
        // Preparation reports local identity errors. CloudKit saves run independently.
        async let retryPreparation: Void = retryUpgrades()
        await advanceLocalTimers()
        var report = InboxReport()
        var cursor = inboxToken
        var restarted = false
        var committable = true
        var held: [DeviceEnvelope] = []
        var fetched = false
        while true {
            let changes: InboxChanges
            do {
                guard permit.isValid else { return fetched ? report : gateClosedReport() }
                changes = try await transport.fetchInboxChanges(of: deviceID, since: cursor, permit: permit)
            } catch is DeviceTrafficClosedBeforeFetch {
                return fetched ? report : gateClosedReport()
            } catch DeviceTransportError.changeTokenExpired where !restarted {
                cursor = nil
                restarted = true
                committable = true
                held = []
                continue
            } catch DeviceTransportError.notAuthenticated {
                permit.access.reportAuthenticationFailure(in: permit.epoch)
                throw DeviceTransportError.notAuthenticated
            } catch {
                try await retryPreparation
                throw error
            }
            fetched = true
            // Finish local list writes before applying this page to those peers.
            // The saves themselves can still be pending when the page is processed.
            try await retryPreparation
            let page = try await process(changes.envelopes, malformed: changes.malformedRecordNames,
                                         failed: changes.failedRecordNames, carrying: held, permit: permit, into: &report)
            held = page.held
            guard permit.isValid else { return report }
            committable = committable && page.settled
            if committable, held.isEmpty {
                do { try permit.checked { inboxToken = changes.newToken } }
                catch { break }
            }
            cursor = changes.newToken
            guard changes.moreComing else { break }
        }
        report.held = held.count
        try await advanceTimers()
        // After the batch, so marking a removed pairing revoked cannot unsettle it.
        for (pairing, event) in await retryUnpairNotices() {
            report.unpairNotices.append(event)
            if event == .sent { report.sentUnpairNotices.insert(pairing) }
        }
        return report
    }

    /// Nothing was fetched; says so when that is because device traffic closed, not a revoked pairing.
    private func gateClosedReport() -> InboxReport {
        var report = InboxReport()
        report.gateClosedBeforeFetch = (try? upgradeAccess.token()) == nil
        return report
    }

    /// Processes one page, or the records of a named fetch, with the
    /// messages still held from earlier pages, and deletes what settled.
    /// Pairing messages go first, in protocol order (a reveal before a
    /// confirmation), then approval-closed messages, then the rest; held
    /// messages are retried after any message took effect.
    func process(_ envelopes: [DeviceEnvelope], malformed: [String], failed: [String], carrying carried: [DeviceEnvelope],
                 permit: DeviceSendPermit, into report: inout InboxReport) async throws -> (settled: Bool, held: [DeviceEnvelope]) {
        // Even malformed records and an empty page's token belong to the
        // account that issued the fetch. Leave the whole stale batch for retry.
        if permit.isValid {
            var updated = report
            do {
                let page = try await processCurrentBatch(envelopes, malformed: malformed, failed: failed, carrying: carried,
                                                         permit: permit, into: &updated)
                if permit.isValid {
                    report = updated
                    return page
                }
            } catch {
                if permit.isValid { throw error }
            }
        }
        for name in Set((envelopes + carried).map(\.recordName) + malformed + failed) { report.recordBusy(name) }
        return (false, [])
    }

    private func processCurrentBatch(_ envelopes: [DeviceEnvelope], malformed: [String], failed: [String], carrying carried: [DeviceEnvelope],
                                     permit: DeviceSendPermit, into report: inout InboxReport) async throws -> (settled: Bool, held: [DeviceEnvelope]) {
        try await resumePairingUndos(permit: permit)
        let fetchedAt = clock.now()
        for envelope in envelopes where firstFetched[envelope.recordName] == nil {
            firstFetched[envelope.recordName] = fetchedAt
        }
        var deletable = malformed
        report.refusals += malformed.map { _ in DeviceMessageRefusal.malformed }
        for name in malformed { report.outcomes[name] = .refused(.malformed) }
        var settled = failed.isEmpty
        report.failed += failed.count
        for name in failed { report.outcomes[name] = .failed }
        let fetchedNames = Set(envelopes.map(\.recordName))
        var pending = (carried.filter { !fetchedNames.contains($0.recordName) } + envelopes).enumerated()
            .sorted { (Self.rank($0.element), $0.offset) < (Self.rank($1.element), $1.offset) }
            .map(\.element)
        var progressed = true
        while progressed, !pending.isEmpty {
            progressed = false
            var held: [DeviceEnvelope] = []
            for envelope in pending {
                guard permit.isValid else { return (false, []) }
                if envelope.expiresAt > clock.now(), ownPublications[envelope.recordName]?.envelope == envelope {
                    firstFetched[envelope.recordName] = nil
                    settled = false
                    continue
                }
                var outcome: Outcome
                do {
                    if recoveredUndoRecords?.epoch == permit.epoch, recoveredUndoRecords?.names.contains(envelope.recordName) == true {
                        outcome = .processed
                    } else { outcome = try await processOne(envelope, upgradeEpoch: permit.epoch) }
                } catch let error as DeviceIdentityError {
                    throw error
                } catch {
                    guard permit.isValid else { return (false, []) }
                    let failures = (failureCounts[envelope.recordName] ?? 0) + 1
                    failureCounts[envelope.recordName] = failures
                    guard failures >= Self.failureLimit else {
                        report.failed += 1
                        report.outcomes[envelope.recordName] = .failed
                        settled = false
                        continue
                    }
                    outcome = .refused(.repeatedFailure, authenticated: false)
                }
                switch outcome {
                case .processed:
                    report.processed += 1
                    report.outcomes[envelope.recordName] = .processed
                    deletable.append(envelope.recordName)
                    progressed = true
                case .refused(let refusal, _):
                    report.refusals.append(refusal)
                    report.outcomes[envelope.recordName] = .refused(refusal)
                    deletable.append(envelope.recordName)
                case .held:
                    report.outcomes[envelope.recordName] = .keptForSession
                    held.append(envelope)
                case .busy:
                    report.recordBusy(envelope.recordName)
                    settled = false
                }
            }
            pending = held
        }
        if !deletable.isEmpty {
            guard permit.isValid else { return (false, pending) }
            do {
                try await transport.deleteMessages(deletable, from: deviceID, permit: permit)
                try permit.checked {}
            } catch {
                if permit.isValid { throw error }
                for name in deletable { report.recordBusy(name) }
                return (false, pending)
            }
        }
        for name in deletable {
            firstFetched[name] = nil
            failureCounts[name] = nil
        }
        return (settled, pending)
    }

    /// Within one transport fetch (one page of a poll, or one named fetch),
    /// pairing kinds come first (ADR 0013), then approval-closed, so a closed
    /// message stored before its request keeps the request from being shown
    /// (ADR 0014), then every other kind.
    static func rank(_ envelope: DeviceEnvelope) -> Int {
        let order: [MessageKind] = [.pairingRequest, .pairingChallenge, .pairingReveal, .pairingConfirmation,
                                    .pairingCancellation, .pairingWithdrawal, .approvalClosed, .unpairNotice]
        return order.firstIndex { Int64($0.rawValue) == envelope.kind } ?? order.count
    }

    /// Applies the refusal rules of ADR 0013 → Sealed messages in order: the
    /// plaintext routing fields, the HPKE mode from the plaintext kind,
    /// decryption, the signed fields against the plaintext ones, the time
    /// rules, replay, the sender's signature, and the kind's binding. The
    /// message ID is reserved before the first suspension.
    private func processOne(_ envelope: DeviceEnvelope, upgradeEpoch: UInt64) async throws -> Outcome {
        let now = clock.now()
        let routing: MessageCodec.Routing
        do {
            routing = try MessageCodec.routing(of: envelope, ownID: deviceID, now: now)
        } catch {
            return .refused(error as? DeviceMessageRefusal ?? .malformed, authenticated: false)
        }
        guard routing.kind.canBeReceived(on: platform) else {
            return .refused(routing.kind.isPairing ? .noSession : .unexpectedKind, authenticated: false)
        }
        if routing.kind.isUpgrade || routing.kind == .cardPublication {
            do { return try await receiveUpgrade(envelope, routing: routing, now: now, fetchedUnder: upgradeEpoch) }
            catch let error as DeviceMessageRefusal { return .refused(error, authenticated: false) }
        }
        let opened: (inner: InnerMessage, session: PairingSessionID?)
        do {
            guard let result = try await open(envelope, routing: routing, now: now) else {
                return .refused(.noSession, authenticated: false)
            }
            opened = result
        } catch let refusal as DeviceMessageRefusal {
            return .refused(refusal, authenticated: false)
        }
        guard (try? upgradeAccess.token()) == upgradeEpoch else { return .busy }
        let inner = opened.inner
        guard !processed.contains(inner.messageID) else { return .refused(.replayed, authenticated: false) }
        guard inFlight.insert(inner.messageID).inserted else { return .busy }
        defer { inFlight.remove(inner.messageID) }
        let outcome = routing.kind.isPairing
            ? try await handlePairingMessage(inner, recordName: envelope.recordName, pskSession: opened.session, now: now, epoch: upgradeEpoch)
            : try await handlePeerMessage(inner, envelope: envelope, now: now, epoch: upgradeEpoch)
        guard (try? upgradeAccess.token()) == upgradeEpoch else { return .busy }
        switch outcome {
        case .processed, .refused(_, authenticated: true):
            processed.insert(inner.messageID, until: UnixTime.date(inner.expiresAt))
        case .refused, .held, .busy:
            break
        }
        return outcome
    }

    /// Opens a message. PSK-mode kinds need a session that can hold them: a
    /// request only the current initiator session, a withdrawal also a
    /// retired one. Returns nil when no session can, and which session's
    /// pre-shared key opened the message.
    private func open(_ envelope: DeviceEnvelope, routing: MessageCodec.Routing,
                      now: Date) async throws -> (inner: InnerMessage, session: PairingSessionID?)? {
        guard routing.kind.usesPreSharedKey else {
            let listed = try await registry.list().device(routing.sender)
            let current = session.flatMap { $0.peerID == routing.sender && $0.isOpen(at: now) && !$0.added ? $0 : nil }
            var scopes: [PairingID] = []
            if let listed, listed.card.isHybrid || (routing.kind == .unpairNotice && listed.usesCandidateForUnpair) {
                scopes.append(listed.pairingID)
            }
            if let pending = current?.pairingID, !scopes.contains(pending) { scopes.append(pending) }
            guard !scopes.isEmpty else { throw DeviceMessageRefusal.unknownSender }
            for scope in scopes {
                do {
                    return (try MessageCodec.open(envelope, routing: routing, ownID: deviceID, identity: identity,
                                                  scope: scope.rawValue, preSharedKey: nil, now: now), nil)
                } catch DeviceMessageRefusal.decryptionFailed where scope != scopes.last { continue }
            }
            throw DeviceMessageRefusal.decryptionFailed
        }
        if sessionSendPermit?.isValid == false { abandonPairingForAccountChange() }
        var candidates = [session].compactMap { $0 }.filter { !$0.added }
        if routing.kind == .pairingWithdrawal || routing.kind == .pairingCancellation {
            let permit = try upgradeAccess.permit()
            candidates += undoWindows.live(at: now, permit: permit, owner: identity.frozenCard)
        }
        candidates = candidates.filter { candidate in
            guard candidate.isOpen(at: now) else { return false }
            switch routing.kind {
            case .pairingRequest, .pairingWithdrawal: return candidate.role == .initiator
            default: return candidate.peerID == routing.sender
            }
        }
        for (index, candidate) in candidates.enumerated() {
            do {
                let inner = try MessageCodec.open(envelope, routing: routing, ownID: deviceID, identity: identity,
                                                  scope: candidate.qr.sessionID.rawValue, preSharedKey: candidate.qr.preSharedKey, now: now)
                return (inner, candidate.qr.sessionID)
            } catch DeviceMessageRefusal.decryptionFailed where index < candidates.count - 1 {
                continue
            }
        }
        return nil
    }

    /// Kinds 6–8 and 10–13 come from a device on the list. A message from the open
    /// session's peer that is not on the list yet, that is bound to the
    /// pairing this session is replacing, or that is an unpair notice, is
    /// held until the session ends, so a notice from before a removal and a
    /// new pairing cannot end the new pairing.
    private func handlePeerMessage(_ inner: InnerMessage, envelope: DeviceEnvelope, now: Date, epoch: UInt64) async throws -> Outcome {
        let list = try await registry.list()
        let open = session.flatMap { $0.isOpen(at: now) && !$0.added ? $0 : nil }
        let fromSessionPeer = open?.peerID == inner.sender
        guard let entry = list.device(inner.sender) else {
            guard fromSessionPeer, let key = open?.peerMessageKey else {
                return .refused(.unknownSender, authenticated: false)
            }
            return inner.hasValidSignature(from: key) ? .held : .refused(.badSignature, authenticated: false)
        }
        if fromSessionPeer, let pending = open?.pairingID, pending != entry.pairingID,
           inner.payload.prefix(16) == pending.rawValue, let candidate = open?.peerMessageKey {
            return inner.hasValidSignature(from: candidate) ? .held : .refused(.badSignature, authenticated: false)
        }
        // An unpair may finish removing a revoked pin. Its signature and payload
        // must still match the exact stored entry before the conditional write.
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch, pairing: inner.kind == .unpairNotice ? nil : entry.pairingID)
        guard permit.isValid else { return .busy }
        let signingCard = try inner.kind == .unpairNotice ? entry.unpairCard() : entry.card
        guard inner.hasValidSignature(from: signingCard) else {
            return .refused(.badSignature, authenticated: false)
        }
        if fromSessionPeer, inner.kind == .unpairNotice { return .held }
        let outcome: Outcome
        do {
            if inner.kind.isApproval {
                outcome = try await applyApproval(inner, envelope: envelope, from: entry, holdingMismatch: fromSessionPeer, permit: permit)
            } else {
                outcome = try await apply(inner, from: entry, now: now, permit: permit)
            }
        } catch {
            if !permit.isValid { return .busy }
            throw error
        }
        guard inner.kind == .unpairNotice || permit.isValid else { return .busy }
        if case .refused(.bindingMismatch, _) = outcome, fromSessionPeer { return .held }
        return outcome
    }

    private func apply(_ inner: InnerMessage, from entry: PairedDevice, now: Date, permit: DeviceSendPermit) async throws -> Outcome {
        switch inner.kind {
        case .unpairNotice:
            return await applyUnpairNotice(inner.payload, from: entry, permit: permit)
        case .deliveryCheck:
            guard let payload = try? PairingIDPayload(decoding: inner.payload) else {
                return .refused(.malformed, authenticated: true)
            }
            guard payload.pairingID == entry.pairingID else { return .refused(.bindingMismatch, authenticated: true) }
            let reply = DeliveryCheckReplyPayload(pairingID: entry.pairingID, checkMessageID: inner.messageID)
            let sealed = try seal(.deliveryCheckReply, reply.encoded, to: entry.card,
                                  lifetime: MessageKind.deliveryCheckLifetime, now: now)
            try await transport.send(sealed.envelope, permit: permit)
            try await registry.apply(.recordReached(entry.deviceID, pairingID: entry.pairingID, at: now), permit: permit)
            return .processed
        case .deliveryCheckReply:
            guard let payload = try? DeliveryCheckReplyPayload(decoding: inner.payload) else {
                return .refused(.malformed, authenticated: true)
            }
            guard payload.pairingID == entry.pairingID, let check = pendingChecks[payload.checkMessageID],
                  check.messageID == payload.checkMessageID, check.peer == entry.deviceID,
                  check.pairingID == entry.pairingID, check.expiresAt > now else {
                return .refused(.bindingMismatch, authenticated: true)
            }
            try await registry.apply(.recordDeliveryCheck(entry.deviceID, pairingID: entry.pairingID, messageID: payload.checkMessageID,
                                                          result: .replied(at: now)), permit: permit)
            pendingChecks[payload.checkMessageID] = nil
            return .processed
        default:
            return .refused(.unexpectedKind, authenticated: true)
        }
    }

    func applyUnpairNotice(_ bytes: Data, from entry: PairedDevice, permit: DeviceSendPermit) async -> Outcome {
        guard let payload = try? PairingIDPayload(decoding: bytes) else { return .refused(.malformed, authenticated: true) }
        guard payload.pairingID == entry.pairingID else { return .refused(.bindingMismatch, authenticated: true) }
        do {
            guard try await commit(.remove(entry.deviceID, pairingID: entry.pairingID), permit: permit) == .applied
            else { return .processed }
        } catch { return .busy } // Keep the verified notice until its trust-reducing write succeeds.
        let effects = endSessions(with: entry.deviceID, pairingID: entry.pairingID)
        if !effects.isEmpty { await perform(effects) }
        return .processed
    }
}
