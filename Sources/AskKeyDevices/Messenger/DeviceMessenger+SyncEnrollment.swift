import Foundation

/// The messenger's one sync enrollment: an attempt being started, then its session. It runs
/// beside any phone pairing session; each opens only the messages its own QR secret sealed.
struct SyncEnrollmentSlot {
    let attempt: UUID
    let permit: DeviceSendPermit
    /// Member: keeps the result of a verified kind 3.
    var onConfirmation: (@Sendable (SyncEnrollmentResult) async throws -> Void)?
    var session: SyncEnrollmentSession?
}

/// What a joining Mac's kind 3 confirms, and so what its person consents to.
public struct SyncEnrollmentConfirmationRequest: Equatable, Sendable {
    public let libraryID: SyncID
    /// This Mac.
    public let joinerID: DeviceID
    /// `T`. It is a secret of the two Macs, so it goes into no log and no view.
    public let transcript: SyncDigest
}

/// Enrollment pairing between two Macs (credential-sync spec → Enrollment pairing). The member
/// starts with `startSyncEnrollment`, the joining Mac pastes the link into `joinSyncEnrollment`,
/// and both follow `syncEnrollmentPhase`. The App owns everything after kind 3: it persists the
/// result, and on the joining Mac submits the sealed kind 3 afterwards. Nothing here writes the
/// paired-device list.
///
/// There is one session at a time, and an `attempt` names it. Every call acts on the one that it
/// was made for, or without a name on the one that was open then, also after it has waited: one
/// that has begun meanwhile is left alone. Of two starts, the one that was called last gets the
/// place, and the other throws `sessionEnded`.
extension DeviceMessenger {
    /// The current or last enrollment's phase, or nil before any.
    public var syncEnrollmentPhase: SyncEnrollmentPhase? {
        if let slot = syncEnrollment, !slot.permit.isValid { abandonSyncEnrollmentForAccountChange() }
        return syncEnrollment?.session?.phase(at: clock.now())
    }

    /// The same for one attempt: nil also when another one has taken its place.
    public func syncEnrollmentPhase(of attempt: UUID) -> SyncEnrollmentPhase? {
        syncEnrollment?.attempt == attempt ? syncEnrollmentPhase : nil
    }

    /// Member, step 1: ends any open enrollment, starts a new one for the library, publishes this
    /// Mac's card for it (kind 15, purpose 1) and returns the link to show. Throws
    /// `DeviceIdentityError` and transport errors.
    ///
    /// `onConfirmation` gets the result of the verified kind 3 and stores it. Only then does the
    /// message count as processed, and leave the inbox. If it throws, the message stays and is
    /// tried again while the session is open. It may be called more than once with one result.
    ///
    /// It runs inside the poll that fetched kind 3, so it never waits for a poll. The session has
    /// the result only after it, so a cancel meanwhile would still tell the peer (kind 4). The App
    /// therefore looks whether its pairing is open, stores the result and ends the pairing in one
    /// turn of its actor: a kind 4 means that nothing was stored.
    public func startSyncEnrollment(libraryID: SyncID, displayName: String, permit initialPermit: DeviceSendPermit? = nil,
                                    attempt: UUID = UUID(),
                                    onConfirmation: (@Sendable (SyncEnrollmentResult) async throws -> Void)? = nil)
        async throws -> SyncEnrollmentLink {
        guard let card = identity.frozenCard, card.platform == platform else { throw DeviceIdentityError.unusable }
        guard platform == .macOS else { throw DeviceMessengerError.wrongRole }
        let permit = try initialPermit ?? upgradeAccess.permit()
        guard permit.access === upgradeAccess, permit.isValid else { throw DeviceMessengerError.sessionEnded }
        try await endSyncEnrollment()
        let slot = SyncEnrollmentSlot(attempt: attempt, permit: permit, onConfirmation: onConfirmation)
        syncEnrollment = slot
        while syncEnrollment?.attempt == slot.attempt, permit.isValid {
            let new = try SyncEnrollmentSession.initiate(libraryID: libraryID, identity: identity, card: card,
                                                         displayName: displayName, now: clock.now())
            let qr = new.qr
            let publication = try CardPublication.seal(card: card, to: deviceID, id: MessageID(rawValue: qr.sessionID.rawValue)!,
                                                       scope: qr.sessionID.rawValue, purpose: 1, key: CardPublication.qrKey(qr),
                                                       sentAt: UnixTime.seconds(clock.now()), expiresAt: UnixTime.seconds(qr.qrExpiry))
            let name = publication.recordName
            try await journalPublication?(name, true, permit)
            guard syncEnrollment?.attempt == slot.attempt else {
                try await journalPublication?(name, false, permit)
                break
            }
            publishing.insert(name)
            ownPublications[name] = (publication, permit.epoch)
            do {
                try await transport.send(publication, permit: permit)
            } catch CardPublicationError.collision {
                publishing.remove(name)
                ownPublications[name] = nil
                try await journalPublication?(name, false, permit)
                continue
            } catch {
                publishing.remove(name)
                if syncEnrollment?.attempt == slot.attempt { syncEnrollment = nil }
                // An ambiguous save can still appear in the zone.
                await cleanPublications()
                throw error
            }
            publishing.remove(name)
            guard permit.isValid, syncEnrollment?.attempt == slot.attempt, qr.qrExpiry > clock.now() else { break }
            // The link becomes visible only once its card publication is saved.
            syncEnrollment?.session = new
            await cleanPublications()
            guard permit.isValid, syncEnrollment?.attempt == slot.attempt, syncEnrollment?.session?.endReason == nil,
                  qr.qrExpiry > clock.now() else { throw DeviceMessengerError.sessionEnded }
            return new.link
        }
        if syncEnrollment?.attempt == slot.attempt { syncEnrollment = nil }
        await cleanPublications()
        throw DeviceMessengerError.sessionEnded
    }

    /// Joining Mac, step 2: decodes the pasted link, refuses an expired or foreign one, fetches
    /// the member's published card and sends the pairing request. Throws
    /// `PairingQRPayloadError`, `DeviceMessengerError` or `DeviceIdentityError`.
    public func joinSyncEnrollment(linkText: String, displayName: String, permit initialPermit: DeviceSendPermit? = nil,
                                   attempt: UUID = UUID()) async throws {
        let permit = try initialPermit ?? upgradeAccess.permit()
        guard permit.access === upgradeAccess else { throw DeviceMessengerError.sessionEnded }
        try permit.checked {}
        let link = try SyncEnrollmentLink(text: linkText)
        guard let card = identity.frozenCard, card.platform == platform else { throw DeviceIdentityError.unusable }
        guard platform == .macOS else { throw DeviceMessengerError.wrongRole }
        guard clock.now() < link.qrExpiry else { throw PairingQRPayloadError.expired }
        guard let named = transport as? any NamedInboxFetching else { throw DeviceMessengerError.namedFetchUnavailable }
        try await endSyncEnrollment()
        let slot = SyncEnrollmentSlot(attempt: attempt, permit: permit)
        syncEnrollment = slot
        do {
            let envelope = try await fetchSyncPublication(link, from: named, attempt: slot.attempt, permit: permit)
            let published = try CardPublication.openQR(envelope, qr: link.pairing, now: clock.now())
            let list = try await registry.list()
            try permit.checked {}
            guard syncEnrollment?.attempt == slot.attempt else { throw DeviceMessengerError.sessionEnded }
            let new = try SyncEnrollmentSession.respond(to: link, publishedCard: published, identity: identity, card: card,
                                                        displayName: displayName, now: clock.now(), list: list)
            guard link.qrExpiry > clock.now() else { throw DeviceMessengerError.sessionEnded }
            syncEnrollment?.session = new
        } catch {
            if syncEnrollment?.attempt == slot.attempt { syncEnrollment = nil }
            throw error
        }
        await flushSyncEnrollmentOutbox()
        guard syncEnrollment?.attempt == slot.attempt else { throw DeviceMessengerError.sessionEnded }
        do { try permit.checked {} } catch {
            abandonSyncEnrollmentForAccountChange()
            throw error
        }
    }

    /// The code the person typed: code 1 on the member, code 2 on the joining Mac. White space
    /// is removed; anything but six ASCII digits throws `invalidCodeFormat` without counting.
    /// Before there is a code, any entry throws `notAwaitingConfirmation` without counting. A
    /// match is accepted and no further entry is taken (`codeAlreadyAccepted`); a wrong code
    /// throws `wrongCode`, and the third ends the session and tells the peer. Nothing signs here.
    public func enterSyncEnrollmentCode(_ text: String, attempt: UUID? = nil) async throws {
        guard let entered = EnteredPairingCode(text) else { throw DeviceMessengerError.invalidCodeFormat }
        try await currentSyncEnrollmentAfterTimers(attempt)
        guard let check = try syncEnrollment?.session?.acceptEnteredCode(entered, now: clock.now()) else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        if case .wrong(let remaining, let effects) = check {
            await performSyncEnrollment(effects)
            throw DeviceMessengerError.wrongCode(attemptsRemaining: remaining)
        }
    }

    /// Member: whom to ask consent for, from the moment code 1 matched. Nil before, and on the
    /// joining Mac.
    public var syncEnrollmentJoiner: SyncEnrollmentJoiner? { syncEnrollment?.session?.joinerToAdd }

    /// Member: call once the person consented to `joiner` reading every credential and fresh
    /// system authentication succeeded; code 2 is shown from then on. Throws `wrongRole` on the
    /// joining Mac, `codeRequired` before code 1 matched, and `notAwaitingConfirmation` or
    /// `sessionEnded` otherwise, also when the session that is open now is about another one.
    public func acceptSyncEnrollmentConsent(toAdd joiner: SyncEnrollmentJoiner) async throws {
        try await currentSyncEnrollmentAfterTimers(nil)
        if let open = syncEnrollmentJoiner, open != joiner { throw DeviceMessengerError.notAwaitingConfirmation }
        try syncEnrollment?.session?.giveConsent(now: clock.now())
    }

    /// Joining Mac: once code 2 matched, signs kind 3 with the approval key of the identity that
    /// `signer` returns, and returns the result with kind 3 sealed to the member. `signer` asks the
    /// person first. The messenger's own identity never signs here, because on a Mac it asks for
    /// phone pairing alone. Nothing is sent: persist the result, then
    /// `submitSyncEnrollmentConfirmation`. A cancelled or failed prompt signs nothing and counts
    /// nothing; the person may confirm again.
    public func confirmSyncEnrollment(approvalReason: String, attempt: UUID? = nil,
                                      signer: @Sendable (SyncEnrollmentConfirmationRequest) async throws -> any DeviceIdentity)
        async throws -> SyncEnrollmentResult {
        let attempt = try await currentSyncEnrollmentAfterTimers(attempt)
        guard let current = syncEnrollment?.session else { throw DeviceMessengerError.notAwaitingConfirmation }
        guard current.role == .joiner else { throw DeviceMessengerError.wrongRole }
        guard !current.confirmationPending else { throw DeviceMessengerError.confirmationInProgress }
        guard current.codeAccepted || !current.awaitsCode else { throw DeviceMessengerError.codeRequired }
        guard let transcript = current.transcript, let bytes = syncEnrollment?.session?.beginConfirmation() else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        let request = SyncEnrollmentConfirmationRequest(libraryID: current.link.libraryID, joinerID: deviceID, transcript: transcript)
        let signature: Data
        do {
            signature = try await signer(request).signWithApprovalKey(bytes, reason: approvalReason)
        } catch {
            if syncEnrollment?.attempt == attempt {
                syncEnrollment?.session?.abandonConfirmation()
                if (error as? DeviceIdentityError) == .unusable {
                    await performSyncEnrollment(syncEnrollment?.session?.cancel(.identityUnusable, now: clock.now()) ?? [])
                }
            }
            throw error
        }
        // The prompt may have outlasted the session or seen it end.
        if syncEnrollment?.attempt == attempt { await performSyncEnrollment(syncEnrollment?.session?.tick(now: clock.now()) ?? []) }
        guard syncEnrollment?.attempt == attempt, syncEnrollment?.permit.isValid == true,
              syncEnrollment?.session?.confirmationBytes == bytes else {
            if syncEnrollment?.attempt == attempt { syncEnrollment?.session?.abandonConfirmation() }
            throw DeviceMessengerError.sessionEnded
        }
        do {
            guard let result = try syncEnrollment?.session?.confirm(approvalPair: signature, now: clock.now()) else {
                throw DeviceMessengerError.sessionEnded
            }
            return result
        } catch {
            syncEnrollment?.session?.abandonConfirmation()
            if (error as? DeviceIdentityError) == .unusable {
                await performSyncEnrollment(syncEnrollment?.session?.cancel(.identityUnusable, now: clock.now()) ?? [])
            }
            throw error
        }
    }

    /// Joining Mac: submits its sealed kind 3, from this session or persisted before a relaunch.
    /// A save of the same record again changes nothing. `permit` is the one that the session began
    /// with, or after a relaunch `DeviceUpgradeAccess.permit(boundTo:)` for the account that the
    /// enrollment was persisted with, because the message belongs in no other account. Throws
    /// `sessionEnded` once it expired, `malformed` for any other envelope, and transport errors.
    public func submitSyncEnrollmentConfirmation(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws {
        guard envelope.kind == Int64(MessageKind.pairingConfirmation.rawValue), envelope.sender == deviceID.text else {
            throw DeviceMessageRefusal.malformed
        }
        guard envelope.expiresAt > clock.now(), permit.belongs(to: upgradeAccess) else { throw DeviceMessengerError.sessionEnded }
        try await transport.send(envelope, permit: permit)
    }

    /// Cancel, closing the sheet, or locking management. Before kind 3 the peer is told; from
    /// kind 3 on nothing is sent and the App's enrollment state decides what follows.
    public func cancelSyncEnrollment(attempt: UUID? = nil) async {
        guard let slot = syncEnrollment, attempt.map({ $0 == slot.attempt }) ?? true else { return }
        if syncEnrollment?.session == nil {
            syncEnrollment = nil
            return
        }
        await performSyncEnrollment(syncEnrollment?.session?.cancel(.cancelled, now: clock.now()) ?? [])
        await cleanPublications()
    }

    /// Ends the enrollment locally when the CloudKit account changes: a cancellation belongs to
    /// the old account and must not be sent through the new one.
    public func abandonSyncEnrollmentForAccountChange() {
        syncEnrollment?.permit.invalidate()
        if syncEnrollment?.session == nil { syncEnrollment = nil }
        syncEnrollment?.session?.close(.cancelled)
    }

    /// Expiry, the joining Mac's withdrawal 60 seconds after a request without a challenge, and
    /// resending queued messages. `poll()` runs it; an enrollment sheet can also call it on a timer.
    public func advanceSyncEnrollmentTimers() async {
        guard let slot = syncEnrollment else { return }
        guard slot.permit.isValid else { return abandonSyncEnrollmentForAccountChange() }
        await performSyncEnrollment(syncEnrollment?.session?.tick(now: clock.now()) ?? [])
    }

    // MARK: Inbox

    /// Whether this Mac takes kind 2: only while it is an open enrollment's joining Mac.
    var isSyncEnrollmentResponder: Bool {
        guard let session = syncEnrollment?.session else { return false }
        return session.role == .joiner && session.isOpen(at: clock.now())
    }

    /// The member's card publication while it must stay in the inbox.
    var liveSyncPublication: String? {
        guard let session = syncEnrollment?.session, session.keepsPublication(at: clock.now()) else { return nil }
        return session.qr.sessionID.description
    }

    /// Opens a PSK-mode message with the enrollment's QR secret when the session can take its
    /// kind from its sender. Nil when it cannot, or when it did not open and `othersRemain`, so
    /// that a phone pairing session can try.
    func openSyncEnrollmentMessage(_ envelope: DeviceEnvelope, routing: MessageCodec.Routing, now: Date,
                                   othersRemain: Bool) throws -> (inner: InnerMessage, session: PairingSessionID?)? {
        if let slot = syncEnrollment, !slot.permit.isValid { abandonSyncEnrollmentForAccountChange() }
        guard let session = syncEnrollment?.session, session.isOpen(at: now), session.accepts(routing.kind, from: routing.sender)
        else { return nil }
        do {
            let inner = try MessageCodec.open(envelope, routing: routing, ownID: deviceID, identity: identity,
                                              scope: session.qr.sessionID.rawValue, preSharedKey: session.qr.preSharedKey, now: now)
            return (inner, session.qr.sessionID)
        } catch DeviceMessageRefusal.decryptionFailed where othersRemain {
            return nil
        }
    }

    func isSyncEnrollmentSession(_ id: PairingSessionID?) -> Bool {
        id != nil && id == syncEnrollment?.session?.qr.sessionID
    }

    /// Kinds 1–5 and 9 that the enrollment's QR secret opened.
    func handleSyncEnrollmentMessage(_ inner: InnerMessage, recordName: String, sessionID: PairingSessionID?,
                                     now: Date, epoch: UInt64) async throws -> Outcome {
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch)
        let list = try await registry.list()
        guard permit.isValid else { return .busy }
        if let slot = syncEnrollment, !slot.permit.isValid { abandonSyncEnrollmentForAccountChange() }
        guard isSyncEnrollmentSession(sessionID), let slot = syncEnrollment, var verified = slot.session,
              verified.isOpen(at: clock.now()) else { return .refused(.noSession, authenticated: false) }
        if inner.kind == .pairingConfirmation, verified.result == nil, let onConfirmation = slot.onConfirmation {
            // Verified on a copy: the session has the result only once it is stored.
            _ = try verified.handlePeerMessage(inner, now: now, list: list)
            if let result = verified.result {
                do { try await onConfirmation(result) } catch { return .busy }
                guard syncEnrollment?.attempt == slot.attempt else { return .processed }
            }
        }
        let outcome: PairingOutcome?
        do {
            switch inner.kind {
            case .pairingRequest:
                outcome = try syncEnrollment?.session?.handleRequest(inner, firstFetchedAt: firstFetched[recordName] ?? now,
                                                                     now: now, list: list)
            case .pairingWithdrawal:
                outcome = syncEnrollment?.session?.handleWithdrawal(inner, now: now)
            default:
                outcome = try syncEnrollment?.session?.handlePeerMessage(inner, now: now, list: list)
            }
        } catch DeviceIdentityError.unusable {
            syncEnrollment?.session?.close(.identityUnusable)
            throw DeviceIdentityError.unusable
        }
        switch outcome {
        case .accepted(let effects)?:
            await performSyncEnrollment(effects)
            return .processed
        case .refused(let refusal, let authenticated)?:
            return .refused(refusal, authenticated: authenticated)
        case .held?:
            return .held
        case nil:
            return .refused(.noSession, authenticated: false)
        }
    }

    // MARK: Helpers

    /// Ends an open enrollment before another starts, telling the peer before kind 3. Of several starts that wait here, only
    /// the newest goes on, in whatever order they come back.
    private func endSyncEnrollment() async throws {
        syncEnrollmentStarts += 1
        let start = syncEnrollmentStarts
        while let attempt = syncEnrollment?.attempt {
            await cancelSyncEnrollment(attempt: attempt)
            guard start == syncEnrollmentStarts else { throw DeviceMessengerError.sessionEnded }
            if syncEnrollment?.attempt == attempt { syncEnrollment = nil }
        }
    }

    /// Applies the timers, then returns the attempt the person is acting on: `named`, or the one that was open when they did.
    @discardableResult
    private func currentSyncEnrollmentAfterTimers(_ named: UUID?) async throws -> UUID {
        let attempt = named ?? syncEnrollment?.attempt
        await advanceSyncEnrollmentTimers()
        guard let slot = syncEnrollment, slot.session != nil, slot.attempt == attempt else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        return slot.attempt
    }

    private func performSyncEnrollment(_ effects: [PairingEffect]) async {
        for case .send(let envelope) in effects { syncEnrollment?.session?.outbox.append(envelope) }
        await flushSyncEnrollmentOutbox()
    }

    /// Sends each queued message once. A message that fails stays queued and is resent with the
    /// same message ID; an expired one is dropped.
    private func flushSyncEnrollmentOutbox() async {
        guard let slot = syncEnrollment else { return }
        guard slot.permit.isValid else { return abandonSyncEnrollmentForAccountChange() }
        var attempted = Set<String>()
        while syncEnrollment?.attempt == slot.attempt,
              let envelope = syncEnrollment?.session?.outbox.first(where: { !attempted.contains($0.recordName) }) {
            attempted.insert(envelope.recordName)
            if envelope.expiresAt <= clock.now() {
                syncEnrollment?.session?.outbox.removeAll { $0.recordName == envelope.recordName }
                continue
            }
            do {
                try await transport.send(envelope, permit: slot.permit)
                if syncEnrollment?.attempt == slot.attempt, slot.permit.isValid {
                    syncEnrollment?.session?.outbox.removeAll { $0.recordName == envelope.recordName }
                    syncEnrollment?.session?.messageSent(envelope)
                }
            } catch {
                continue
            }
        }
    }

    private func fetchSyncPublication(_ link: SyncEnrollmentLink, from named: any NamedInboxFetching, attempt: UUID,
                                      permit: DeviceSendPermit) async throws -> DeviceEnvelope {
        while syncEnrollment?.attempt == attempt && !Task.isCancelled {
            try permit.checked {}
            guard clock.now() < link.qrExpiry else { throw PairingQRPayloadError.expired }
            let result = try await named.fetchMessages(named: [link.sessionID.description], from: link.memberID, permit: permit)
            try permit.checked {}
            guard syncEnrollment?.attempt == attempt else { throw DeviceMessengerError.sessionEnded }
            if let envelope = result.envelopes.first { return envelope }
            guard result.malformedRecordNames.isEmpty else { throw DeviceMessageRefusal.malformed }
            let wait = min(link.qrExpiry.timeIntervalSince(clock.now()), max(1, result.retryAfter ?? 2))
            try await clock.sleep(for: max(0, wait))
        }
        throw DeviceMessengerError.sessionEnded
    }
}
