import Foundation

/// ADR 0015's pairing between two Macs for sync enrollment (credential-sync spec → Enrollment
/// pairing; ADR 0017 → Joining a Mac, steps 1–6). The member shows the sync link and is the
/// initiator; the joining Mac pastes it and is the responder. Kinds 1, 2, 9, 4 and 5 keep their
/// payloads, PSK, lifetimes, late fetch, withdrawal and 10-minute session; the request carries
/// the joining Mac's card and name, the challenge the member's. Both cards must be a Mac's. The
/// transcript binds the 122-byte link, and with it the library ID. It performs no I/O and
/// writes no paired-device entry.
///
/// Two codes follow from the transcript. Code 1 is shown on the joining Mac once its reveal is
/// sent and typed on the member. Code 2 is shown on the member once code 1 matched and the
/// person consented with fresh system authentication, and typed on the joining Mac. Entry
/// follows ADR 0013 on both sides: six ASCII digits once white space is removed, a
/// constant-time compare, and the third wrong entry ends the session. Only once code 2 matched
/// may the joining Mac's approval key sign its kind 3 (role 3), and no cancellation follows
/// kind 3: its PSK ends with the session, and the member's confirmation is the Add.
struct SyncEnrollmentSession: PairingSessionDerivations {
    enum Role: Hashable, Sendable {
        /// Shows the link: the initiator.
        case member
        /// Pastes the link: the responder.
        case joiner
    }

    let role: Role
    let link: SyncEnrollmentLink
    let expiry: Date
    let identity: any DeviceIdentity
    let ownCard: DeviceCard
    private let ownDisplayName: String

    var qr: PairingQRPayload { link.pairing }

    /// Member: the frozen request's message ID, and the nonce of its challenge.
    private var frozenRequestID: MessageID?
    private var nonce: Data?
    /// Joining Mac: its request's digest and when it was first sent, and the member's published card.
    private var requestDigest: Data?
    private var requestSentAt: Date?
    private var publishedCard: DeviceCard?
    /// Joining Mac: the secret its request commits to, revealed only after a verified challenge
    /// and kept in memory only; its reveal, and whether the transport accepted it.
    private var revealSecret: Data?
    private var reveal: DeviceEnvelope?
    private(set) var revealSent = false
    /// Both: the joining Mac's commitment, and the digest of the frozen challenge.
    private var commitment: Data?
    private var challengeDigest: Data?

    private(set) var peer: PairingSession.Peer?
    private(set) var transcript: SyncDigest?
    private(set) var joinerCode: PairingCode?
    private(set) var memberCode: PairingCode?
    /// Wrong entries of the code this side checks: code 1 on the member, code 2 on the joining Mac.
    private var wrongCodeAttempts = 0
    /// The code this side checks matched, and no further entry is taken.
    private(set) var codeAccepted = false
    /// Member: the person consented with fresh system authentication, so code 2 is shown.
    private(set) var consented = false
    /// Joining Mac: an approval prompt for its kind 3 is open.
    private(set) var confirmationPending = false
    private(set) var result: SyncEnrollmentResult?
    private(set) var endReason: PairingEndReason?
    var outbox: [DeviceEnvelope] = []

    private init(role: Role, link: SyncEnrollmentLink, identity: any DeviceIdentity, ownCard: DeviceCard, displayName: String) {
        self.role = role
        self.link = link
        expiry = link.qrExpiry.addingTimeInterval(PairingSession.sessionExtension)
        self.identity = identity
        self.ownCard = ownCard
        ownDisplayName = DeviceDisplayName.clean(displayName)
    }

    /// Member: a new session for the library with a random session ID and QR secret, a QR
    /// expiry 5 minutes ahead and a session expiry 5 minutes after that.
    static func initiate(libraryID: SyncID, identity: any DeviceIdentity, card: DeviceCard, displayName: String,
                         now: Date) throws -> SyncEnrollmentSession {
        guard card.platform == .macOS else { throw DeviceMessengerError.wrongRole }
        let qr = try PairingQRPayload(sessionID: .random(), secret: RandomBytes.make(32),
                                      qrExpiry: UnixTime.date(UnixTime.seconds(now)).addingTimeInterval(PairingSession.qrLifetime),
                                      initiatorID: card.deviceID, cardCommitment: PairingQRPayload.commitment(to: card.bytes))
        return SyncEnrollmentSession(role: .member, link: SyncEnrollmentLink(pairing: qr, libraryID: libraryID), identity: identity,
                                     ownCard: card, displayName: displayName)
    }

    /// Joining Mac: refuses an expired link, a card that is not a Mac's or not the one the link
    /// commits to, and keys this Mac or a paired device already uses; then queues the PSK-mode request.
    static func respond(to link: SyncEnrollmentLink, publishedCard: DeviceCard, identity: any DeviceIdentity, card: DeviceCard,
                        displayName: String, now: Date, list: PairedDeviceList) throws -> SyncEnrollmentSession {
        guard now < link.qrExpiry else { throw PairingQRPayloadError.expired }
        guard card.platform == .macOS, publishedCard.platform == .macOS, link.memberID == publishedCard.deviceID,
              link.pairing.cardCommitment == PairingQRPayload.commitment(to: publishedCard.bytes) else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        var session = SyncEnrollmentSession(role: .joiner, link: link, identity: identity, ownCard: card, displayName: displayName)
        guard !session.conflicts(publishedCard, list: list) else { throw DeviceMessengerError.keyConflict }
        let secret = RandomBytes.make(32)
        let commitment = PairingDerivation.commitment(sessionID: link.sessionID, secret: secret)
        session.publishedCard = publishedCard
        session.revealSecret = secret
        session.commitment = commitment
        let payload = PairingRequestPayload(sessionID: link.sessionID, card: card, commitment: commitment,
                                            displayName: session.ownDisplayName)
        guard let sealed = try session.seal(.pairingRequest, payload.encoded, to: publishedCard, now: now) else {
            throw PairingQRPayloadError.expired
        }
        session.requestDigest = sealed.inner.digest
        session.requestSentAt = now
        session.outbox = [sealed.envelope]
        return session
    }

    // MARK: State

    func isOpen(at now: Date) -> Bool { endReason == nil && now < expiry }

    /// The device whose session messages this side accepts: the member named in the link, or
    /// the joining Mac whose request was frozen.
    var peerID: DeviceID? { role == .joiner ? link.memberID : peer?.card.deviceID }

    /// The card that signs the peer's messages. The joining Mac knows the member's from its
    /// publication before any challenge.
    var peerMessageKey: DeviceCard? { role == .joiner ? publishedCard : peer?.card }

    /// Whether this session's PSK may open a message of this kind from this sender.
    func accepts(_ kind: MessageKind, from sender: DeviceID) -> Bool {
        switch kind {
        case .pairingRequest, .pairingWithdrawal: return role == .member
        default: return peerID == sender
        }
    }

    /// The member's card publication stays until the QR expiry, unless the session ended or completed.
    func keepsPublication(at now: Date) -> Bool {
        role == .member && endReason == nil && result == nil && now < link.qrExpiry
    }

    func phase(at now: Date) -> SyncEnrollmentPhase {
        if let endReason { return .ended(endReason) }
        if let result { return .confirmed(result) }
        guard now < expiry else { return .ended(.expired) }
        let summary = peer.map { PairingPeer(deviceID: $0.card.deviceID, platform: $0.card.platform, displayName: $0.displayName) }
        let remaining = PairingSession.maximumCodeAttempts - wrongCodeAttempts
        switch role {
        case .member:
            guard let summary else { return .showingLink(link) }
            guard transcript != nil else { return .waitingForJoiner(peer: summary) }
            guard codeAccepted else { return .enteringJoinerCode(peer: summary, attemptsRemaining: remaining) }
            guard consented, let memberCode else { return .consent(peer: summary) }
            return .showingMemberCode(memberCode, peer: summary)
        case .joiner:
            guard let summary, let joinerCode, revealSent else { return .waitingForChallenge }
            return codeAccepted ? .memberCodeAccepted(peer: summary)
                : .showingJoinerCode(joinerCode, peer: summary, attemptsRemaining: remaining)
        }
    }

    // MARK: Incoming messages

    /// Member, kind 1. The PSK opened, so the sender read the link. Freezes the first fully
    /// verified request from a Mac fetched by 30 seconds after the QR expiry; a second one ends
    /// the session.
    mutating func handleRequest(_ inner: InnerMessage, firstFetchedAt: Date, now: Date,
                                list: PairedDeviceList) throws -> PairingOutcome {
        guard role == .member else { return .refused(.unexpectedKind, authenticated: false) }
        let payload: PairingRequestPayload
        do { payload = try PairingRequestPayload(decoding: inner.payload) } catch {
            return .refused(Self.refusal(error), authenticated: false)
        }
        guard payload.card.platform == .macOS, payload.card.deviceID == inner.sender else {
            return .refused(.routingMismatch, authenticated: false)
        }
        guard inner.hasValidSignature(from: payload.card) else { return .refused(.badSignature, authenticated: false) }
        guard payload.sessionID == link.sessionID else { return .refused(.bindingMismatch, authenticated: true) }
        if frozenRequestID != nil {
            guard result == nil else { return .refused(.bindingMismatch, authenticated: true) }
            return .accepted(end(.secondRequest, now: now))
        }
        guard firstFetchedAt <= link.qrExpiry.addingTimeInterval(PairingSession.lateFetchAllowance) else {
            return .refused(.requestTooLate, authenticated: true)
        }
        guard !conflicts(payload.card, list: list) else { return .refused(.keyConflict, authenticated: true) }
        // Seal the challenge before changing any state, so that a failure leaves the request to be processed again as the
        // first one.
        let nonce = RandomBytes.make(32)
        let challenge = PairingChallengePayload(sessionID: link.sessionID, requestDigest: inner.digest, card: ownCard,
                                                nonce: nonce, displayName: ownDisplayName)
        let sealed = try seal(.pairingChallenge, challenge.encoded, to: payload.card, now: now)
        frozenRequestID = inner.messageID
        peer = PairingSession.Peer(card: payload.card, displayName: payload.displayName)
        commitment = payload.commitment
        self.nonce = nonce
        guard let sealed else { return .accepted([]) }
        challengeDigest = sealed.inner.digest
        return .accepted([.send(sealed.envelope)])
    }

    /// Member, kind 5: accepted from any Mac that read the link.
    mutating func handleWithdrawal(_ inner: InnerMessage, now: Date) -> PairingOutcome {
        guard role == .member else { return .refused(.unexpectedKind, authenticated: false) }
        let payload: PairingWithdrawalPayload
        do { payload = try PairingWithdrawalPayload(decoding: inner.payload) } catch {
            return .refused(Self.refusal(error), authenticated: false)
        }
        guard payload.card.platform == .macOS, payload.card.deviceID == inner.sender else {
            return .refused(.routingMismatch, authenticated: false)
        }
        guard inner.hasValidSignature(from: payload.card) else { return .refused(.badSignature, authenticated: false) }
        guard payload.sessionID == link.sessionID else { return .refused(.bindingMismatch, authenticated: true) }
        return endByPeer(sender: inner.sender, now: now)
    }

    /// Kinds 2, 3, 4 and 9, which only the session's peer may send.
    mutating func handlePeerMessage(_ inner: InnerMessage, now: Date, list: PairedDeviceList) throws -> PairingOutcome {
        guard let peerID, inner.sender == peerID, let key = peerMessageKey else {
            return .refused(.unknownSender, authenticated: false)
        }
        guard inner.hasValidSignature(from: key) else { return .refused(.badSignature, authenticated: false) }
        switch inner.kind {
        case .pairingChallenge: return try handleChallenge(inner, now: now, list: list)
        case .pairingReveal: return handleReveal(inner, now: now)
        case .pairingConfirmation: return handleConfirmation(inner)
        case .pairingCancellation:
            do {
                guard try PairingCancellationPayload(decoding: inner.payload).sessionID == link.sessionID else {
                    return .refused(.bindingMismatch, authenticated: true)
                }
            } catch {
                return .refused(Self.refusal(error), authenticated: true)
            }
            return endByPeer(sender: inner.sender, now: now)
        default:
            return .refused(.unexpectedKind, authenticated: true)
        }
    }

    /// Joining Mac, kind 2: checks the challenge against its own request and the member's
    /// published card, freezes it, derives `T` and both codes, and queues the reveal; code 1 is
    /// shown once the transport accepted the reveal. A verified challenge with other bytes ends
    /// the session, because the secret is revealed for one challenge only. A first challenge
    /// processed 60 seconds or more after the request withdraws it instead, even when the fetch
    /// that found it began in time.
    private mutating func handleChallenge(_ inner: InnerMessage, now: Date, list: PairedDeviceList) throws -> PairingOutcome {
        guard role == .joiner else { return .refused(.unexpectedKind, authenticated: true) }
        let payload: PairingChallengePayload
        do { payload = try PairingChallengePayload(decoding: inner.payload) } catch {
            return .refused(Self.refusal(error), authenticated: true)
        }
        guard payload.sessionID == link.sessionID, let requestDigest, payload.requestDigest == requestDigest,
              payload.card == publishedCard else {
            return .refused(.bindingMismatch, authenticated: true)
        }
        if let challengeDigest {
            guard inner.digest != challengeDigest else { return .accepted([]) }
            guard result == nil else { return .refused(.bindingMismatch, authenticated: true) }
            return .accepted(end(.conflictingChallenge, now: now))
        }
        if let requestSentAt, now >= requestSentAt.addingTimeInterval(PairingSession.challengeTimeout) {
            return .accepted(end(.noChallenge, now: now))
        }
        guard !conflicts(payload.card, list: list) else { return .refused(.keyConflict, authenticated: true) }
        guard let commitment, let revealSecret else { return .refused(.bindingMismatch, authenticated: true) }
        // Seal the reveal before changing any state, so that a failure leaves the challenge to
        // be processed again as the first one.
        let revealPayload = PairingRevealPayload(sessionID: link.sessionID, challengeDigest: inner.digest, secret: revealSecret)
        let sealed = try seal(.pairingReveal, revealPayload.encoded, to: payload.card, now: now)
        challengeDigest = inner.digest
        peer = PairingSession.Peer(card: payload.card, displayName: payload.displayName)
        derive(joinerCard: ownCard, memberCard: payload.card, commitment: commitment, nonce: payload.nonce,
               joinerSecret: revealSecret)
        guard let sealed else { return .accepted([]) }
        reveal = sealed.envelope
        return .accepted([.send(sealed.envelope)])
    }

    /// Member, kind 9, from the frozen joining Mac: the reveal must name this session and this
    /// side's challenge. A secret that does not match the request's commitment ends the session;
    /// a matching one completes `T` and both codes. A repeated reveal is ignored.
    private mutating func handleReveal(_ inner: InnerMessage, now: Date) -> PairingOutcome {
        guard role == .member else { return .refused(.unexpectedKind, authenticated: true) }
        let payload: PairingRevealPayload
        do { payload = try PairingRevealPayload(decoding: inner.payload) } catch {
            return .refused(Self.refusal(error), authenticated: true)
        }
        guard payload.sessionID == link.sessionID, let challengeDigest, payload.challengeDigest == challengeDigest,
              let commitment, let nonce, let peer else {
            return .refused(.bindingMismatch, authenticated: true)
        }
        guard transcript == nil else { return .accepted([]) }
        guard PairingDerivation.commitment(sessionID: link.sessionID, secret: payload.secret) == commitment else {
            return .accepted(end(.commitmentMismatch, now: now))
        }
        derive(joinerCard: peer.card, memberCard: ownCard, commitment: commitment, nonce: nonce, joinerSecret: payload.secret)
        return .accepted([])
    }

    /// Member, kind 3: the joining Mac's role-3 confirmation. It is held until code 2 is shown,
    /// then verified against `T`, the library ID and the joining Mac's approval keys. The same
    /// confirmation again changes nothing.
    private mutating func handleConfirmation(_ inner: InnerMessage) -> PairingOutcome {
        guard role == .member else { return .refused(.unexpectedKind, authenticated: true) }
        guard let transcript, let peer, consented else { return .held }
        let confirmation: SyncEnrollmentConfirmation
        do { confirmation = try SyncEnrollmentConfirmation(decoding: inner.payload) } catch {
            return .refused(Self.refusal(error), authenticated: true)
        }
        guard confirmation.isValid(libraryID: link.libraryID, transcript: transcript, joinerCard: peer.card) else {
            return .refused(.bindingMismatch, authenticated: true)
        }
        if let result {
            return result.confirmation == confirmation ? .accepted([]) : .refused(.bindingMismatch, authenticated: true)
        }
        result = makeResult(peer: peer, transcript: transcript, confirmation: confirmation, sealed: nil)
        return .accepted([])
    }

    /// A withdrawal or cancellation ends the session. A member that verified kind 3 refuses
    /// one, since a joining Mac sends none after kind 3. A joining Mac ends even after signing
    /// its kind 3, since a member cancels only before it verified one, and then adds no one.
    private mutating func endByPeer(sender: DeviceID, now: Date) -> PairingOutcome {
        if role == .member, result != nil { return .refused(.bindingMismatch, authenticated: true) }
        return .accepted(end(.cancelledByPeer, now: now, tellPeer: sender != peerID))
    }

    // MARK: The person's actions

    /// Code entry is open: the transcript exists, the joining Mac's reveal was sent, and no
    /// code was accepted yet.
    var awaitsCode: Bool {
        endReason == nil && result == nil && transcript != nil && !codeAccepted && (role == .member || revealSent)
    }

    /// Checks the code the person typed, in constant time: code 1 on the member, code 2 on the
    /// joining Mac. A match is accepted and the session takes no further entry; a wrong code
    /// counts as one attempt, and the third ends the session with a cancellation to the peer.
    mutating func acceptEnteredCode(_ entered: EnteredPairingCode, now: Date) throws -> PairingSession.CodeCheck {
        guard !codeAccepted else { throw DeviceMessengerError.codeAlreadyAccepted }
        guard awaitsCode, let code = role == .member ? joinerCode : memberCode else {
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        guard isOpen(at: now) else { throw DeviceMessengerError.sessionEnded }
        if code.matches(entered) {
            codeAccepted = true
            return .accepted
        }
        wrongCodeAttempts += 1
        let remaining = PairingSession.maximumCodeAttempts - wrongCodeAttempts
        return .wrong(attemptsRemaining: remaining, effects: remaining > 0 ? [] : end(.codeMismatch, now: now))
    }

    /// Member: whom the consent is about, from the moment code 1 matched.
    var joinerToAdd: SyncEnrollmentJoiner? {
        guard role == .member, codeAccepted, let peer, let transcript else { return nil }
        return SyncEnrollmentJoiner(card: peer.card, displayName: peer.displayName, transcript: transcript)
    }

    /// Member: the person agreed that the named Mac will read every credential, and fresh
    /// system authentication succeeded. Code 2 is shown from now on.
    mutating func giveConsent(now: Date) throws {
        guard role == .member else { throw DeviceMessengerError.wrongRole }
        guard endReason == nil, result == nil, transcript != nil, !consented else { throw DeviceMessengerError.notAwaitingConfirmation }
        guard codeAccepted else { throw DeviceMessengerError.codeRequired }
        guard isOpen(at: now) else { throw DeviceMessengerError.sessionEnded }
        consented = true
    }

    /// Joining Mac: the 103 bytes its approval key signs, once code 2 matched and until kind 3
    /// exists; nil otherwise, so no approval-key signature exists before code 2 matched.
    var confirmationBytes: Data? {
        guard role == .joiner, endReason == nil, result == nil, codeAccepted, let transcript else { return nil }
        return SyncEnrollmentDerivation.confirmationBytes(libraryID: link.libraryID, joinerID: ownCard.deviceID, transcript: transcript)
    }

    /// Starts the joining Mac's confirmation: returns the bytes to sign and refuses further
    /// confirmations until it is confirmed or abandoned.
    mutating func beginConfirmation() -> Data? {
        guard !confirmationPending, let bytes = confirmationBytes else { return nil }
        confirmationPending = true
        return bytes
    }

    /// The approval prompt failed or the session moved on; the person may confirm again.
    mutating func abandonConfirmation() {
        confirmationPending = false
    }

    /// Joining Mac: builds kind 3 with the approval pair over `confirmationBytes`, its `s` made
    /// low, checks it against its own card, seals it to the member and records the result.
    /// Nothing is queued: the caller persists the sealed kind 3 before submitting it.
    mutating func confirm(approvalPair: Data, now: Date) throws -> SyncEnrollmentResult {
        guard confirmationBytes != nil, let transcript, let peer else { throw DeviceMessengerError.notAwaitingConfirmation }
        guard isOpen(at: now) else { throw DeviceMessengerError.sessionEnded }
        let confirmation = SyncEnrollmentConfirmation(joinerID: ownCard.deviceID, transcript: transcript,
                                                      signature: SyncSignature.normalized(approvalPair))
        guard confirmation.isValid(libraryID: link.libraryID, transcript: transcript, joinerCard: ownCard) else {
            throw DeviceIdentityError.unusable
        }
        guard let sealed = try seal(.pairingConfirmation, confirmation.bytes, to: peer.card, now: now) else {
            throw DeviceMessengerError.sessionEnded
        }
        let result = makeResult(peer: peer, transcript: transcript, confirmation: confirmation, sealed: sealed.envelope)
        self.result = result
        confirmationPending = false
        return result
    }

    /// Ends the session. Before kind 3 the peer is told: a joining Mac without a challenge
    /// withdraws, any other side cancels. From kind 3 on nothing is sent.
    mutating func cancel(_ reason: PairingEndReason, now: Date) -> [PairingEffect] {
        end(reason, now: now)
    }

    /// Ends the session without telling the peer, for example after an account change.
    mutating func close(_ reason: PairingEndReason) {
        if endReason == nil { endReason = reason }
        outbox.removeAll()
    }

    /// The transport accepted a queued message.
    mutating func messageSent(_ envelope: DeviceEnvelope) {
        if envelope.recordName == reveal?.recordName { revealSent = true }
    }

    /// Expiry, which ends a session without a result silently, and the joining Mac's
    /// withdrawal 60 seconds after its request when no challenge has arrived.
    mutating func tick(now: Date) -> [PairingEffect] {
        guard endReason == nil, result == nil else { return [] }
        if now >= expiry {
            // A cancellation now would already be expired; the peer's session ends at the same time.
            close(.expired)
            return []
        }
        if role == .joiner, peer == nil, let requestSentAt,
           now >= requestSentAt.addingTimeInterval(PairingSession.challengeTimeout) {
            return end(.noChallenge, now: now)
        }
        return []
    }

    // MARK: Helpers

    private mutating func derive(joinerCard: DeviceCard, memberCard: DeviceCard, commitment: Data, nonce: Data, joinerSecret: Data) {
        let hash = SyncEnrollmentDerivation.transcript(link: link.bytes, joinerCard: joinerCard.bytes, commitment: commitment,
                                                       memberCard: memberCard.bytes, nonce: nonce, joinerSecret: joinerSecret)
        transcript = hash
        joinerCode = SyncEnrollmentDerivation.joinerCode(qrSecret: link.pairing.secret, transcript: hash)
        memberCode = SyncEnrollmentDerivation.memberCode(qrSecret: link.pairing.secret, transcript: hash)
    }

    private func makeResult(peer: PairingSession.Peer, transcript: SyncDigest, confirmation: SyncEnrollmentConfirmation,
                            sealed: DeviceEnvelope?) -> SyncEnrollmentResult {
        let own = (card: ownCard, name: ownDisplayName), other = (card: peer.card, name: peer.displayName)
        let (member, joiner) = role == .member ? (own, other) : (other, own)
        return SyncEnrollmentResult(libraryID: link.libraryID, memberCard: member.card, memberDisplayName: member.name,
                                    joinerCard: joiner.card, joinerDisplayName: joiner.name, transcript: transcript,
                                    enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: transcript),
                                    deadline: SyncEnrollmentDerivation.deadline(qrExpiry: link.qrExpiry),
                                    confirmation: confirmation, sealedConfirmation: sealed)
    }

    /// Ends the session before kind 3, telling the peer unless `tellPeer` is false; from kind 3
    /// on it ends it silently.
    private mutating func end(_ reason: PairingEndReason, now: Date, tellPeer: Bool = true) -> [PairingEffect] {
        guard endReason == nil else { return [] }
        endReason = reason
        outbox.removeAll()
        guard tellPeer, result == nil else { return [] }
        let sealed: MessageCodec.Sealed?
        if role == .joiner, peer == nil, let publishedCard {
            let payload = PairingWithdrawalPayload(sessionID: link.sessionID, card: ownCard)
            sealed = try? seal(.pairingWithdrawal, payload.encoded, to: publishedCard, now: now)
        } else if let peer {
            let payload = PairingCancellationPayload(sessionID: link.sessionID)
            sealed = try? seal(.pairingCancellation, payload.encoded, to: peer.card, now: now)
        } else {
            sealed = nil
        }
        return sealed.map { [.send($0.envelope)] } ?? []
    }
}
