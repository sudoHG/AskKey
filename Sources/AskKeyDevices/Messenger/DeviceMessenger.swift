import CryptoKit
import Foundation

public enum DeviceMessengerError: Error, Equatable, Sendable {
    /// No pairing session waits for this side's confirmation: none is open
    /// or it ended, it has no code yet (the initiator has no verified reveal,
    /// or the responder has not sent its reveal), or this side already confirmed.
    case notAwaitingConfirmation
    /// This side's approval prompt is still open; the call counts nothing.
    case confirmationInProgress
    /// Only the initiator enters a code.
    case wrongRole
    /// The initiator has no accepted code; it confirms only after
    /// `enterPairingCode` accepted one. Nothing was sent.
    case codeRequired
    /// The session already accepted a code and takes no further entry. It
    /// does not count as an attempt.
    case codeAlreadyAccepted
    /// The typed code is not six ASCII digits once white space is removed.
    /// It does not count as an attempt.
    case invalidCodeFormat
    /// The typed code did not match. At 0 the session ended and the peer
    /// was told.
    case wrongCode(attemptsRemaining: Int)
    /// The session ended while the person was confirming.
    case sessionEnded
    /// The list already holds 8 devices and the other device is not on it.
    case deviceLimitReached
    /// The other device's keys equal this device's own or another entry's.
    case keyConflict
    /// The device is not on the paired-device list.
    case unknownDevice
    /// The transport cannot fetch records by name (`NamedInboxFetching`).
    case namedFetchUnavailable
}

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

    public init() {}
}

/// One device's side of ADR 0013: it runs pairing sessions as initiator or
/// responder, seals and opens messages, applies every refusal rule, keeps
/// processed message IDs in memory until they expire, answers and tracks
/// delivery checks, sends and applies unpair notices, and commits list
/// changes through the registry. It stores nothing; the caller persists the
/// key blobs, the list (through its store) and `inboxToken`.
///
/// The App-level coordinator (#287) and the iPhone app (#289) wrap it with
/// their authentication, storage and polling schedule.
public actor DeviceMessenger {
    struct PendingCheck {
        let permit: DeviceSendPermit
        let peer: DeviceID
        let pairingID: PairingID
        let sentAt: Date
        let expiresAt: Date
    }

    /// An entry added for a session that ended during the write, whose
    /// removal has not committed yet.
    struct PendingRollback: Hashable {
        let deviceID: DeviceID
        let pairingID: PairingID
    }

    public nonisolated let deviceID: DeviceID
    public nonisolated let platform: DevicePlatform
    let identity: any DeviceIdentity
    let registry: PairedDeviceRegistry
    let transport: any DeviceTransport
    let clock: any DeviceClock
    let approvalHandler: ApprovalMessageHandler?
    let removalHook: PairedDeviceRemovalHook?

    public nonisolated let upgradeAccess: DeviceUpgradeAccess
    var upgradeRetry: [PairingID: Date] = [:]
    var upgradeRetryTasks: [PairingID: Task<Void, Never>] = [:]
    var upgradeInFlight: Set<PairingID> = []
    var sendPermits: [DeviceID: DeviceSendPermit] = [:]
    var changingPeers: [DeviceID: Int] = [:]
    var pairingAttempt: UUID?
    private(set) var sessionSendPermit: DeviceSendPermit?
    private let journalPublication: (@Sendable (String, Bool, DeviceSendPermit) async throws -> Void)?
    var ownPublications: [String: (envelope: DeviceEnvelope, epoch: UInt64)] = [:]
    private var publishing = Set<String>()
    var session: PairingSession?
    /// Changes whenever `session` is replaced, so work that awaited can tell.
    var sessionGeneration = 0
    /// Sessions that added their peer and were replaced before they expired.
    /// They take only cancellations and withdrawals, so each can still undo
    /// its result until its expiry.
    var retiredSessions: [PairingSession] = []
    var processed = ProcessedMessageIDs()
    /// Message IDs being handled right now, reserved before any suspension,
    /// so a message that the zone poll and a named fetch both found takes
    /// effect once.
    var inFlight: Set<MessageID> = []
    var pendingChecks: [MessageID: PendingCheck] = [:]
    /// Rollbacks whose removal failed; `advanceTimers()` retries them.
    var pendingRollbacks: [PendingRollback] = []
    /// When each record was first fetched, for the 30-second freezing rule.
    var firstFetched: [String: Date] = [:]
    var failureCounts: [String: Int] = [:]
    var isPolling = false
    private var adoptedChecksEpoch: UInt64?
    /// The inbox change token after the last fully processed fetch.
    public internal(set) var inboxToken: InboxChangeToken?

    /// `approvalHandler` receives every verified kind 10–13 message (ADR
    /// 0014); without one they are refused as `unexpectedKind`.
    /// The hook runs before a removal write or immediately after an atomic replacement.
    public init(identity: any DeviceIdentity, platform: DevicePlatform, registry: PairedDeviceRegistry,
                transport: any DeviceTransport, clock: any DeviceClock, upgradeAccess: DeviceUpgradeAccess, inboxToken: InboxChangeToken? = nil,
                approvalHandler: ApprovalMessageHandler? = nil, removalHook: PairedDeviceRemovalHook? = nil,
                journalPublication: (@Sendable (String, Bool, DeviceSendPermit) async throws -> Void)? = nil) {
        self.identity = identity
        self.platform = platform
        self.registry = registry
        self.transport = transport
        self.clock = clock
        self.upgradeAccess = upgradeAccess
        self.inboxToken = inboxToken
        self.approvalHandler = approvalHandler
        self.removalHook = removalHook
        self.journalPublication = journalPublication
        deviceID = DeviceID(messagePublicKey: identity.messagePublicKey)
    }

    /// Seals kind 10–13 messages with this device's identity and clock.
    public nonisolated var sealer: DeviceMessageSealer {
        DeviceMessageSealer(identity: identity, clock: clock)
    }

    // MARK: Pairing

    /// The current or last session's phase, or nil before any session.
    public var pairingPhase: PairingPhase? {
        if let sessionSendPermit, !sessionSendPermit.isValid { abandonPairingForAccountChange() }
        return session?.phase
    }

    /// Initiator, step 1: ends any open session that has not added its peer,
    /// then starts a new one and returns the QR payload to show. Throws
    /// `DeviceIdentityError`.
    public func startPairing(displayName: String, permit initialPermit: DeviceSendPermit? = nil) async throws -> PairingQRPayload {
        guard let card = identity.frozenCard, card.platform == platform else { throw DeviceIdentityError.unusable }
        guard platform == .macOS else { throw DeviceMessengerError.wrongRole }
        let permit = try initialPermit ?? upgradeAccess.permit()
        guard permit.access === upgradeAccess, permit.isValid else { throw DeviceMessengerError.sessionEnded }
        let attempt = UUID()
        pairingAttempt = attempt
        await endOpenSession()
        while pairingAttempt == attempt, permit.isValid {
            let new = try PairingSession.initiate(identity: identity, card: card, displayName: displayName, now: clock.now())
            let qr = new.qr
            let publication = try CardPublication.seal(card: card, to: deviceID, id: MessageID(rawValue: qr.sessionID.rawValue)!,
                                                       scope: qr.sessionID.rawValue, purpose: 1, key: CardPublication.qrKey(qr),
                                                       sentAt: UnixTime.seconds(clock.now()), expiresAt: UnixTime.seconds(qr.qrExpiry))
            let name = publication.recordName
            try await journalPublication?(name, true, permit)
            guard pairingAttempt == attempt else {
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
                // An ambiguous save can still appear in the zone.
                await cleanPublications()
                throw error
            }
            publishing.remove(name)
            guard permit.isValid, pairingAttempt == attempt, qr.qrExpiry > clock.now() else { break }
            replaceSession(with: new, permit: permit)
            await cleanPublications()
            guard permit.isValid, pairingAttempt == attempt, session?.endReason == nil, qr.qrExpiry > clock.now()
            else { throw DeviceMessengerError.sessionEnded }
            return qr
        }
        await cleanPublications()
        throw DeviceMessengerError.sessionEnded
    }

    /// Responder, step 2: decodes the scanned text, refuses an expired or
    /// foreign code, and sends the pairing request. Throws
    /// `PairingQRPayloadError`, `DeviceMessengerError` or `DeviceIdentityError`.
    public func joinPairing(scannedText: String, displayName: String, attempt: UUID = UUID(),
                            permit initialPermit: DeviceSendPermit? = nil) async throws {
        let permit = try initialPermit ?? upgradeAccess.permit()
        guard permit.access === upgradeAccess else { throw DeviceMessengerError.sessionEnded }
        try permit.checked {}
        pairingAttempt = attempt
        let qr = try PairingQRPayload(text: scannedText)
        guard let card = identity.frozenCard, card.platform == platform else { throw DeviceIdentityError.unusable }
        guard platform == .iOS else { throw DeviceMessengerError.wrongRole }
        guard clock.now() < qr.qrExpiry else { throw PairingQRPayloadError.expired }
        guard let named = transport as? any NamedInboxFetching else { throw DeviceMessengerError.namedFetchUnavailable }
        let envelope = try await fetchPublication(qr, from: named, attempt: attempt, permit: permit)
        let published = try CardPublication.openQR(envelope, qr: qr, now: clock.now())
        let list = try await registry.list()
        try permit.checked {}
        guard pairingAttempt == attempt else { throw DeviceMessengerError.sessionEnded }
        let new = try PairingSession.respond(to: qr, publishedCard: published, identity: identity, card: card, displayName: displayName,
                                             now: clock.now(), list: list)
        await endOpenSession()
        try permit.checked {}
        guard pairingAttempt == attempt, qr.qrExpiry > clock.now() else { throw DeviceMessengerError.sessionEnded }
        replaceSession(with: new, permit: permit)
        await flushOutbox()
        guard pairingAttempt == attempt else { throw DeviceMessengerError.sessionEnded }
        do { try permit.checked {} }
        catch {
            abandonPairingForAccountChange()
            throw error
        }
    }

    /// Initiator, step 5: the person typed the code the responder shows.
    /// White space is removed; anything but six ASCII digits throws
    /// `invalidCodeFormat` at once, without counting; before a verified
    /// reveal there is no code, so any entry throws `notAwaitingConfirmation`
    /// without counting. A match accepts the
    /// entry: the phase becomes `codeAccepted`, the session takes no further
    /// entry (`codeAlreadyAccepted`), and the person confirms with
    /// `confirmPairing(approvalReason:)`. A wrong code throws `wrongCode`
    /// with the attempts left, and the third ends the session and tells the
    /// responder. Nothing here signs.
    public func enterPairingCode(_ text: String) async throws {
        guard let entered = EnteredPairingCode(text) else { throw DeviceMessengerError.invalidCodeFormat }
        _ = try await currentSessionAfterTimers()
        guard let check = try session?.acceptEnteredCode(entered, now: clock.now()) else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        if case .wrong(let remaining, let effects) = check {
            await perform(effects)
            throw DeviceMessengerError.wrongCode(attemptsRemaining: remaining)
        }
    }

    /// Step 5, both sides: signs this side's confirmation with the approval
    /// key and sends it. The responder confirms on the device that shows
    /// the code; on an iPhone the signature asks for Face ID or Touch ID.
    /// The initiator confirms only while its session is open and holds an
    /// accepted code, and otherwise throws `codeRequired` and sends
    /// nothing; the Mac's system authentication belongs inside the
    /// identity's `signWithApprovalKey`, which only this call reaches. A
    /// cancelled or failed prompt sends nothing and counts nothing, and the
    /// person may confirm again without typing the code again. The peer is
    /// added once its verified confirmation is also held.
    public func confirmPairing(approvalReason: String) async throws {
        let generation = try await currentSessionAfterTimers()
        guard let current = session else { throw DeviceMessengerError.notAwaitingConfirmation }
        guard !current.confirmationPending else { throw DeviceMessengerError.confirmationInProgress }
        guard current.awaitsConfirmation, current.isOpen(at: clock.now()) else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        guard current.role == .responder || current.codeAccepted else { throw DeviceMessengerError.codeRequired }
        try await signAndConfirm(approvalReason: approvalReason, generation: generation)
    }

    /// Applies the timers, then checks that the session the person saw is
    /// still current. Returns its generation.
    private func currentSessionAfterTimers() async throws -> Int {
        let generation = sessionGeneration
        await perform(session?.tick(now: clock.now()) ?? [])
        // Sending while the timers ran may have let another session replace it.
        guard generation == sessionGeneration else { throw DeviceMessengerError.sessionEnded }
        guard session != nil else { throw DeviceMessengerError.notAwaitingConfirmation }
        return generation
    }

    private func signAndConfirm(approvalReason: String, generation: Int) async throws {
        guard generation == sessionGeneration else { throw DeviceMessengerError.sessionEnded }
        guard let bytes = session?.beginConfirmation() else { throw DeviceMessengerError.notAwaitingConfirmation }
        do {
            try await sign(bytes, approvalReason: approvalReason, generation: generation)
        } catch {
            if generation == sessionGeneration { session?.abandonConfirmation() }
            throw error
        }
    }

    private func sign(_ bytes: Data, approvalReason: String, generation: Int) async throws {
        let signature: Data
        do {
            signature = try await identity.signWithApprovalKey(bytes, reason: approvalReason)
        } catch DeviceIdentityError.unusable {
            if generation == sessionGeneration { await perform(session?.cancel(.identityUnusable, now: clock.now()) ?? []) }
            throw DeviceIdentityError.unusable
        }
        // The prompt may have outlasted the session or seen it end.
        await perform(session?.tick(now: clock.now()) ?? [])
        guard sessionSendPermit?.isValid == true, generation == sessionGeneration, session?.confirmationBytes == bytes else {
            throw DeviceMessengerError.sessionEnded
        }
        let effects: [PairingEffect]
        do {
            effects = try session?.confirm(approvalSignature: signature, now: clock.now()) ?? []
        } catch DeviceIdentityError.unusable {
            await perform(session?.cancel(.identityUnusable, now: clock.now()) ?? [])
            throw DeviceIdentityError.unusable
        }
        await perform(effects)
    }

    /// Cancel, closing the pairing sheet, or locking management. It changes
    /// nothing once this side has added the peer.
    public func cancelPairing() async {
        pairingAttempt = nil
        await perform(session?.cancel(.cancelled, now: clock.now()) ?? [])
        await cleanPublications()
    }

    /// Invalidate a responder's work locally when its CloudKit account disappears.
    /// A withdrawal belongs to the old account and must not be sent through the new one.
    public func abandonPairingForAccountChange(attempt: UUID? = nil) {
        if let attempt, attempt != pairingAttempt { return }
        pairingAttempt = nil
        sessionGeneration += 1
        sessionSendPermit?.invalidate()
        sessionSendPermit = nil
        session?.close(.cancelled)
        retiredSessions.removeAll()
    }

    public func cancelPairingAttempt(_ attempt: UUID) async {
        if pairingAttempt == attempt { await cancelPairing() }
    }

    private func fetchPublication(_ qr: PairingQRPayload, from named: any NamedInboxFetching, attempt: UUID, permit: DeviceSendPermit) async throws -> DeviceEnvelope {
        while pairingAttempt == attempt && !Task.isCancelled {
            try permit.checked {}
            guard clock.now() < qr.qrExpiry else { throw PairingQRPayloadError.expired }
            let result = try await named.fetchMessages(named: [qr.sessionID.description], from: qr.initiatorID, permit: permit)
            try permit.checked {}
            guard pairingAttempt == attempt else { throw DeviceMessengerError.sessionEnded }
            if let envelope = result.envelopes.first { return envelope }
            guard result.malformedRecordNames.isEmpty else { throw DeviceMessageRefusal.malformed }
            let wait = min(qr.qrExpiry.timeIntervalSince(clock.now()), max(1, result.retryAfter ?? 2))
            try await clock.sleep(for: max(0, wait))
        }
        throw DeviceMessengerError.sessionEnded
    }

    func cleanPublications() async {
        let live = session.flatMap { $0.role == .initiator && !$0.added && $0.endReason == nil && $0.qr.qrExpiry > clock.now()
            ? $0.qr.sessionID.description : nil }
        var obsolete = ownPublications.keys.filter { $0 != live && !publishing.contains($0) }
        guard !obsolete.isEmpty, let epoch = try? upgradeAccess.token() else { return }
        do {
            let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch)
            let stale = obsolete.filter { ownPublications[$0]?.epoch != epoch }
            if !stale.isEmpty {
                guard let fetcher = transport as? any NamedInboxFetching else { return }
                let fetched = try await fetcher.fetchMessages(named: stale, from: deviceID, permit: permit)
                let verified = Set(fetched.envelopes.filter { ownPublications[$0.recordName]?.envelope == $0 }.map(\.recordName))
                obsolete.removeAll { stale.contains($0) && !verified.contains($0) }
            }
            try await transport.deleteMessages(obsolete, from: deviceID, permit: permit)
            for name in obsolete {
                try upgradeAccess.checked(epoch) {}
                try await journalPublication?(name, false, permit)
                ownPublications[name] = nil
            }
        } catch { /* Retry at the next poll. */ }
    }

    func endOpenSession() async {
        guard let session, session.isOpen(at: clock.now()) else { return }
        await perform(self.session?.cancel(.cancelled, now: clock.now()) ?? [])
    }

    func replaceSession(with new: PairingSession, permit: DeviceSendPermit) {
        if let old = session, old.added, old.isOpen(at: clock.now()) {
            retiredSessions.append(old)
        }
        session = new
        sessionSendPermit?.invalidate()
        sessionSendPermit = permit
        sessionGeneration += 1
    }

    /// Ends every session with a peer the person removed or that removed
    /// this device, before any suspension, so that no session can add the
    /// peer back afterwards. Returns the effects that still need sending.
    func endSessions(with peer: DeviceID) -> [PairingEffect] {
        retiredSessions.removeAll { $0.peerID == peer }
        guard let current = session, current.peerID == peer, current.isOpen(at: clock.now()) else { return [] }
        let effects = session?.cancel(.peerRemoved, now: clock.now()) ?? []
        session?.close(.peerRemoved)
        return effects
    }

    // MARK: Timers

    /// Applies every time-dependent rule: session expiry, the responder's
    /// withdrawal 60 seconds after a request without a challenge, delivery
    /// checks that expired without a reply, resending queued session
    /// messages, and forgetting processed IDs whose messages expired.
    /// `poll()` calls it; a pairing sheet can also call it on a timer.
    public func advanceTimers() async throws {
        try await retryUpgrades()
        await advanceLocalTimers()
    }

    func advanceLocalTimers() async {
        let now = clock.now()
        processed.prune(now: now)
        await cleanPublications()
        await adoptStoredChecks()
        for rollback in pendingRollbacks { await roll(back: rollback) }
        retiredSessions.removeAll { !$0.isOpen(at: now) }
        await perform(session?.tick(now: now) ?? [])
        if session?.needsAdd == true { await perform([.addPeer]) }
        for (id, check) in pendingChecks where check.expiresAt <= now {
            let written = try? await registry.apply(.recordDeliveryCheck(check.peer, pairingID: check.pairingID,
                                                                          result: .noReply(sentAt: check.sentAt)), permit: check.permit)
            if written != nil || !check.permit.isValid, pendingChecks[id]?.permit === check.permit {
                pendingChecks[id] = nil
            }
        }
    }

    /// A check recorded as pending by an earlier run cannot be answered in
    /// this one; it becomes unanswered when its lifetime ends.
    private func adoptStoredChecks() async {
        guard let epoch = try? upgradeAccess.token(), adoptedChecksEpoch != epoch, let list = try? await registry.list(),
              (try? upgradeAccess.token()) == epoch else { return }
        adoptedChecksEpoch = epoch
        let earlier = pendingChecks
        pendingChecks = earlier.filter { $0.value.permit.isValid }
        for device in list.devices {
            guard case .pending(let sentAt) = device.lastDeliveryCheck, !upgradeAccess.isRevoked(device.pairingID) else { continue }
            let id = earlier.first { _, check in
                check.peer == device.deviceID && check.pairingID == device.pairingID && check.sentAt == sentAt
            }?.key ?? .random()
            guard pendingChecks[id] == nil else { continue }
            let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch, pairing: device.pairingID)
            pendingChecks[id] = PendingCheck(permit: permit, peer: device.deviceID, pairingID: device.pairingID, sentAt: sentAt,
                                             expiresAt: sentAt.addingTimeInterval(MessageKind.deliveryCheckLifetime))
        }
    }

    // MARK: Effects

    /// Performs the current session's effects. An undo is performed by the
    /// inbox, which can report a failed removal.
    func perform(_ effects: [PairingEffect]) async {
        let generation = sessionGeneration
        for effect in effects {
            guard generation == sessionGeneration else { return }
            switch effect {
            case .send(let envelope):
                session?.outbox.append(envelope)
            case .addPeer:
                await addSessionPeer(generation: generation)
            case .undo:
                assertionFailure("undo effects are performed by the inbox")
            }
        }
        await flushOutbox()
    }

    /// Adds the session's peer with the entry the session built, which
    /// carries the approval flag when a macOS initiator pairs with an iOS
    /// responder (ADR 0014 → Approvers), on both sides. On the Mac the
    /// Vault accepts that flag only in this add.
    private func addSessionPeer(generation: Int) async {
        let now = clock.now()
        guard let current = session, current.needsAdd, current.isOpen(at: now),
              let entry = current.entry(pairedAt: now) else { return }
        do {
            guard entry.card.compressedPublicKeys.isDisjoint(with: identity.compressedPublicKeys) else {
                throw PairedDeviceListError.keyConflict
            }
            guard let sessionSendPermit else { return }
            try await commit(.add(entry), permit: sessionSendPermit)
            // The session may have ended while the list was written, for
            // example by Cancel, a cancellation or a removal; then it stores nothing.
            guard sessionSendPermit.isValid, generation == sessionGeneration, let current = session, current.isOpen(at: clock.now()) else {
                await roll(back: PendingRollback(deviceID: entry.deviceID, pairingID: entry.pairingID))
                return
            }
            session?.peerAdded()
        } catch let error as PairedDeviceListError {
            guard generation == sessionGeneration else { return }
            let reason: PairingEndReason = error == .limitReached ? .deviceLimitReached : .keyConflict
            let effects = session?.addFailed(reason, now: now) ?? []
            for case .send(let envelope) in effects { session?.outbox.append(envelope) }
        } catch {
            // The store failed; `advanceTimers()` tries again while the session is open.
        }
    }

    /// Removes an entry whose session ended while it was written. A removal
    /// that fails is kept and retried by `advanceTimers()` until it commits
    /// or the entry is gone or replaced, because the entry can carry the
    /// approval flag of a pairing the person cancelled (ADR 0014, #336).
    func roll(back rollback: PendingRollback) async {
        do {
            try await commit(.remove(rollback.deviceID, pairingID: rollback.pairingID))
            pendingRollbacks.removeAll { $0 == rollback }
        } catch {
            if !pendingRollbacks.contains(rollback) { pendingRollbacks.append(rollback) }
        }
    }

    /// Sends each queued session message once. A message that fails stays
    /// queued and is resent with the same message ID; an expired one is dropped.
    func flushOutbox() async {
        let generation = sessionGeneration
        guard let sessionSendPermit else { return }
        guard sessionSendPermit.isValid else { abandonPairingForAccountChange(); return }
        var attempted = Set<String>()
        while generation == sessionGeneration,
              let envelope = session?.outbox.first(where: { !attempted.contains($0.recordName) }) {
            attempted.insert(envelope.recordName)
            if envelope.expiresAt <= clock.now() {
                session?.outbox.removeAll { $0.recordName == envelope.recordName }
                continue
            }
            do {
                try await transport.send(envelope, permit: sessionSendPermit)
                if generation == sessionGeneration, sessionSendPermit.isValid {
                    session?.outbox.removeAll { $0.recordName == envelope.recordName }
                    session?.messageSent(envelope.recordName)
                }
            } catch {
                continue
            }
        }
    }

    /// Commits a list change, calling the removal hook first for every
    /// entry the change removes.
    @discardableResult
    func commit(_ change: PairedDeviceChange, permit: DeviceSendPermit? = nil) async throws -> PairedDeviceChangeOutcome {
        switch change {
        case .add:
            guard let permit else { throw DeviceMessageRefusal.bindingMismatch }
            return try await registry.apply(change, permit: permit) { [removalHook] entry in await removalHook?(entry) }
        case .remove(let id, let pairingID):
            try upgradeAccess.serialized {
                try permit?.checked {}
                try registry.latchRemoval(pairingID)
                upgradeAccess.revoke(pairingID)
            }
            beginChangingPeer(id)
            defer { endChangingPeer(id) }
            return try await registry.apply(change, permit: permit) { [removalHook] entry in await removalHook?(entry) }
        default: return try await registry.apply(change, permit: permit)
        }
    }

    func dropChecks(for peer: DeviceID) {
        pendingChecks = pendingChecks.filter { $0.value.peer != peer }
    }
}
