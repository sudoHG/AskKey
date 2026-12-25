import Foundation

/// The joining Mac's kind 3 (credential-sync spec → Enrollment pairing): ADR 0015's confirmation
/// layout with role 3, sync joiner,
///
///     role (1) = 3 || joiner ID (16) || T (32) || approval pair (3,373) over
///         S("enrollment confirmation") || library ID || joiner ID || T
///
/// The pair follows the sync rules: both halves verify under the joiner card's approval keys, and
/// `s` is low. The phone's `PairingConfirmationPayload` refuses role 3, and this type refuses
/// roles 1 and 2. The member's confirmation is the Add, so no other role exists.
public struct SyncEnrollmentConfirmation: Hashable, Sendable {
    public static let role: UInt8 = 3
    public static let byteCount = 1 + 16 + 32 + HybridSignature.byteCount

    public let joinerID: DeviceID
    public let transcript: SyncDigest
    public let signature: Data
    /// The exact payload as received or encoded.
    public let bytes: Data

    init(joinerID: DeviceID, transcript: SyncDigest, signature: Data) {
        self.joinerID = joinerID
        self.transcript = transcript
        self.signature = signature
        bytes = [Self.role] + joinerID.rawValue + transcript.rawValue + signature
    }

    /// Strict: exactly 3,422 bytes with role 3.
    public init(decoding payload: Data) throws {
        self = try MessagePayload.decode(payload) { reader in
            guard try reader.readByte() == Self.role, let joiner = DeviceID(rawValue: try reader.readBytes(16)),
                  let transcript = SyncDigest(rawValue: try reader.readBytes(SyncDigest.byteCount)) else {
                throw MalformedEncoding()
            }
            return SyncEnrollmentConfirmation(joinerID: joiner, transcript: transcript,
                                              signature: try reader.readBytes(HybridSignature.byteCount))
        }
    }

    /// Whether this is `joinerCard`'s confirmation of transcript `T` for the library: the signer
    /// and transcript match, `s` is low, and both halves verify under the card's approval keys.
    public func isValid(libraryID: SyncID, transcript: SyncDigest, joinerCard: DeviceCard) -> Bool {
        guard joinerID == joinerCard.deviceID, self.transcript == transcript, SyncSignature.hasLowS(signature) else { return false }
        let signed = SyncEnrollmentDerivation.confirmationBytes(libraryID: libraryID, joinerID: joinerID, transcript: transcript)
        return HybridSignature.verify(signature, data: signed, curve: joinerCard.approvalPublicKey,
                                      lattice: joinerCard.latticeKeys?.approval)
    }
}

/// Whom a member is asked to add, once code 1 matched: the joining Mac's card and name as this session's transcript binds
/// them, so a consent to it holds for no other Mac and no other session.
public struct SyncEnrollmentJoiner: Hashable, Sendable {
    public let card: DeviceCard
    public let displayName: String
    /// `T`
    public let transcript: SyncDigest
}

/// What a completed enrollment pairing gives each Mac (credential-sync spec → Enrollment
/// pairing): the member once it verified the joining Mac's kind 3, the joining Mac once it
/// signed and sealed it. Both sides hold the same values except `sealedConfirmation`. No
/// paired-device entry is added on either Mac.
public struct SyncEnrollmentResult: Hashable, Sendable {
    public let libraryID: SyncID
    public let memberCard: DeviceCard
    /// Self-declared and cleaned, as with every pairing name.
    public let memberDisplayName: String
    public let joinerCard: DeviceCard
    public let joinerDisplayName: String
    /// `T`, which also binds and reopens the joining Mac's Add envelope.
    public let transcript: SyncDigest
    /// `H(S("enrollment tag") ‖ T)`, the Add record's plaintext `enrollmentTag`.
    public let enrollmentTag: SyncDigest
    /// The link's QR expiry plus 24 hours, which both Macs compute.
    public let deadline: Date
    /// The verified kind 3.
    public let confirmation: SyncEnrollmentConfirmation
    /// The joining Mac only: its kind 3 sealed to the member. The caller persists it before
    /// submitting it with `submitSyncEnrollmentConfirmation`, and resubmits it after a relaunch
    /// until its `expiresAt`, the session's original expiry; it is never signed again.
    public let sealedConfirmation: DeviceEnvelope?
}
