import CryptoKit
import Foundation

/// The sync link a member shows to add a Mac (credential-sync spec → Enrollment pairing):
/// `https://askkey.sudohg.com/pair#` and the unpadded Base64url of 122 bytes,
///
///     ADR 0015's 105-byte QR payload || purpose (1) = 1, sync enrollment || library ID (16)
///
/// 194 characters in all. The prefix stays on `/pair`, whose page strips the fragment at once and
/// loads no outside script. Because the first 105 bytes are ADR 0015's payload, card publication
/// (kind 15, purpose 1), its commitment check and the PSK are reused. The iPhone parser
/// (`PairingQRPayload(text:)`) requires 171 characters and refuses this link; this parser
/// requires 194 and purpose 1, and refuses the iPhone's.
public struct SyncEnrollmentLink: Hashable, Sendable {
    public static let purpose: UInt8 = 1
    public static let byteCount = 122
    public static let textLength = 194

    /// The first 105 bytes. Its initiator is the member.
    public let pairing: PairingQRPayload
    public let libraryID: SyncID
    public let bytes: Data

    public init(pairing: PairingQRPayload, libraryID: SyncID) {
        self.pairing = pairing
        self.libraryID = libraryID
        bytes = pairing.bytes + [Self.purpose] + libraryID.rawValue
    }

    /// Throws `PairingQRPayloadError`: `notAPairingCode` without the exact prefix, `malformed`
    /// for anything but a canonical 194-character sync link, the iPhone's link included.
    public init(text: String) throws {
        let prefix = PairingQRPayload.prefix
        guard text.hasPrefix(prefix) else { throw PairingQRPayloadError.notAPairingCode }
        guard text.utf8.count == Self.textLength, let data = Base64URL.decode(String(text.dropFirst(prefix.count))),
              data.count == Self.byteCount, prefix + Base64URL.encode(data) == text else { throw PairingQRPayloadError.malformed }
        var reader = ByteReader(data)
        do {
            guard try reader.readByte() == PairingQRPayload.version,
                  let session = PairingSessionID(rawValue: try reader.readBytes(16)) else { throw MalformedEncoding() }
            let secret = try reader.readBytes(32)
            let time = try reader.readTime()
            guard let member = DeviceID(rawValue: try reader.readBytes(16)) else { throw MalformedEncoding() }
            let pairing = try PairingQRPayload(sessionID: session, secret: secret, qrExpiry: UnixTime.date(time),
                                               initiatorID: member, cardCommitment: reader.readBytes(32))
            guard try reader.readByte() == Self.purpose, let library = SyncID(rawValue: try reader.readBytes(16)) else {
                throw MalformedEncoding()
            }
            try reader.finish()
            self.init(pairing: pairing, libraryID: library)
        } catch { throw PairingQRPayloadError.malformed }
    }

    public var text: String { PairingQRPayload.prefix + Base64URL.encode(bytes) }
    public var sessionID: PairingSessionID { pairing.sessionID }
    public var qrExpiry: Date { pairing.qrExpiry }
    public var memberID: DeviceID { pairing.initiatorID }
}

/// The enrollment derivations of the credential-sync spec → Enrollment pairing. They are pure
/// functions, public so that the specification's test vectors can be checked.
public enum SyncEnrollmentDerivation {
    /// Both enrollment states end at the link's QR expiry plus 24 hours (amendment A7).
    public static let deadlineExtension: TimeInterval = 24 * 60 * 60

    /// `T = H(S("enrollment transcript") ‖ link ‖ joinerCard ‖ commitment ‖ memberCard ‖ nonce ‖ joinerSecret)`,
    /// in ADR 0015's order with the joining Mac as responder. The library ID is bound through the link.
    public static func transcript(link: Data, joinerCard: Data, commitment: Data, memberCard: Data, nonce: Data,
                                  joinerSecret: Data) -> SyncDigest {
        SyncLabel.hash(SyncLabel.v1("enrollment transcript"), link, joinerCard, commitment, memberCard, nonce, joinerSecret)
    }

    /// Code 1, shown on the joining Mac after its reveal and typed on the member.
    public static func joinerCode(qrSecret: Data, transcript: SyncDigest) -> PairingCode {
        code(qrSecret: qrSecret, transcript: transcript, label: "joiner code")
    }

    /// Code 2, shown on the member once code 1 matched and the member authenticated, and typed
    /// on the joining Mac.
    public static func memberCode(qrSecret: Data, transcript: SyncDigest) -> PairingCode {
        code(qrSecret: qrSecret, transcript: transcript, label: "member code")
    }

    /// `H(S("enrollment tag") ‖ T)`, the Add record's plaintext `enrollmentTag`.
    public static func enrollmentTag(transcript: SyncDigest) -> SyncDigest {
        SyncLabel.hash(SyncLabel.v1("enrollment tag"), transcript.rawValue)
    }

    /// The 103 bytes the joining Mac's approval pair covers:
    /// `S("enrollment confirmation") ‖ libraryID ‖ joinerID ‖ T`.
    public static func confirmationBytes(libraryID: SyncID, joinerID: DeviceID, transcript: SyncDigest) -> Data {
        SyncLabel.v1("enrollment confirmation") + libraryID.rawValue + joinerID.rawValue + transcript.rawValue
    }

    public static func deadline(qrExpiry: Date) -> Date { qrExpiry.addingTimeInterval(deadlineExtension) }

    /// From here on the member starts no Add, so that one it has sent is there when the joining Mac scans at the deadline.
    public static func lastHour(before deadline: Date) -> Date { deadline.addingTimeInterval(-60 * 60) }

    /// `K(qrSecret, T, S(label), 4)` read as a big-endian `u32` modulo 1,000,000.
    private static func code(qrSecret: Data, transcript: SyncDigest, label: String) -> PairingCode {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: qrSecret), salt: transcript.rawValue,
                                         info: SyncLabel.v1(label), outputByteCount: 4)
        let value = key.withUnsafeBytes { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        return PairingCode(value: value % 1_000_000)
    }
}
