import Foundation

/// What an enrollment pairing shows the person (credential-sync spec → State machines 1 and 2,
/// up to kind 3). Codes appear only in `showingMemberCode` and `showingJoinerCode`; like every
/// `PairingCode`, they are redacted when printed or logged.
public enum SyncEnrollmentPhase: Hashable, Sendable {
    /// Member: the link is shown and no request has been frozen yet.
    case showingLink(SyncEnrollmentLink)
    /// Member: the request is frozen and the challenge sent; no verified reveal has arrived.
    case waitingForJoiner(peer: PairingPeer)
    /// Member: ask the person to type code 1, which the joining Mac shows.
    case enteringJoinerCode(peer: PairingPeer, attemptsRemaining: Int)
    /// Member: code 1 matched and no further entry is taken. Ask for consent with fresh system
    /// authentication, then call `acceptSyncEnrollmentConsent(toAdd:)`.
    case consent(peer: PairingPeer)
    /// Member: show code 2, which the person types on the joining Mac, until its kind 3 arrives.
    case showingMemberCode(PairingCode, peer: PairingPeer)
    /// Joining Mac: the request is sent, and no verified challenge has arrived or its reveal has
    /// not been sent yet.
    case waitingForChallenge
    /// Joining Mac: show code 1 for the member, and take code 2, which the member shows.
    case showingJoinerCode(PairingCode, peer: PairingPeer, attemptsRemaining: Int)
    /// Joining Mac: code 2 matched and no further entry is taken. Confirm with
    /// `confirmSyncEnrollment(approvalReason:)`, again after a cancelled or failed prompt.
    case memberCodeAccepted(peer: PairingPeer)
    /// The member verified the joining Mac's kind 3, or the joining Mac signed and sealed it.
    /// From here no cancellation is sent: `cancelSyncEnrollment()` and expiry end nothing the
    /// result started. On the joining Mac, a verified cancellation from the member still ends
    /// the session as `cancelledByPeer`, because a member sends one only before it verified a
    /// kind 3, and then it appends no Add.
    case confirmed(SyncEnrollmentResult)
    case ended(PairingEndReason)
}
