import CryptoKit
import Foundation

public enum PairingQRPayloadError: Error, Equatable, Sendable {
    /// The text is not an Ask Key pairing link: it does not start with
    /// exactly `https://askkey.sudohg.com/pair#`.
    case notAPairingCode
    /// The text starts with the link's prefix, but its fragment does not
    /// decode to a canonical v2 invitation.
    case malformed
    /// The code's expiry has passed.
    case expired
}

/// The v2 QR commits to a card published in the initiator's inbox.
public struct PairingQRPayload: Hashable, Sendable {
    public static let prefix = "https://askkey.sudohg.com/pair#"
    public static let version: UInt8 = 2
    public static let byteCount = 105
    public static let textLength = 171
    public static let maximumTextLength = 200

    public let sessionID: PairingSessionID
    let secret: Data
    public let qrExpiry: Date
    public let initiatorID: DeviceID
    public let cardCommitment: Data
    public let bytes: Data

    public init(sessionID: PairingSessionID, secret: Data, qrExpiry: Date, initiatorID: DeviceID, cardCommitment: Data) throws {
        guard secret.count == 32, cardCommitment.count == 32 else { throw PairingQRPayloadError.malformed }
        var writer = ByteWriter()
        writer.append(Self.version)
        writer.append(sessionID.rawValue)
        writer.append(secret)
        writer.appendTime(UnixTime.seconds(qrExpiry))
        writer.append(initiatorID.rawValue)
        writer.append(cardCommitment)
        self.sessionID = sessionID
        self.secret = secret
        self.qrExpiry = UnixTime.date(UnixTime.seconds(qrExpiry))
        self.initiatorID = initiatorID
        self.cardCommitment = cardCommitment
        bytes = writer.data
    }

    public init(text: String) throws {
        guard text.hasPrefix(Self.prefix) else { throw PairingQRPayloadError.notAPairingCode }
        guard text.utf8.count == Self.textLength, let data = Base64URL.decode(String(text.dropFirst(Self.prefix.count))),
              data.count == Self.byteCount, Self.prefix + Base64URL.encode(data) == text else { throw PairingQRPayloadError.malformed }
        var reader = ByteReader(data)
        do {
            guard try reader.readByte() == Self.version, let session = PairingSessionID(rawValue: try reader.readBytes(16))
            else { throw MalformedEncoding() }
            let secret = try reader.readBytes(32)
            let time = try reader.readTime()
            guard let id = DeviceID(rawValue: try reader.readBytes(16)) else { throw MalformedEncoding() }
            try self.init(sessionID: session, secret: secret, qrExpiry: UnixTime.date(time), initiatorID: id,
                          cardCommitment: reader.readBytes(32))
            try reader.finish()
        } catch { throw PairingQRPayloadError.malformed }
    }

    public var text: String { Self.prefix + Base64URL.encode(bytes) }

    static func commitment(to bytes: Data) -> Data { Data(SHA256.hash(data: DomainLabel.v2("QR card") + bytes)) }

    var preSharedKey: HPKEPreSharedKey {
        HPKEPreSharedKey(key: PairingDerivation.preSharedKey(secret: secret, sessionID: sessionID),
                         identifier: sessionID.rawValue)
    }

    public static func == (lhs: PairingQRPayload, rhs: PairingQRPayload) -> Bool { lhs.bytes == rhs.bytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
}

/// The pairing derivations of ADR 0013 → Pairing. They are pure functions,
/// public so that their fixed test vectors can be checked.
public enum PairingDerivation {
    /// HKDF-SHA256 over the pairing secret, with the session ID as salt and
    /// `AskKey pairing psk v2\0` as info, 32 bytes.
    public static func preSharedKey(secret: Data, sessionID: PairingSessionID) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: sessionID.rawValue,
                               info: DomainLabel.pairingPreSharedKey, outputByteCount: 32)
    }

    /// The responder's commitment: SHA-256 over
    /// `AskKey pairing commitment v2\0`, the session ID and the 32-byte
    /// secret it reveals after the challenge.
    public static func commitment(sessionID: PairingSessionID, secret: Data) -> Data {
        Data(SHA256.hash(data: DomainLabel.pairingCommitment + sessionID.rawValue + secret))
    }

    /// SHA-256 over `AskKey pairing transcript v2\0`, the binary QR payload,
    /// the responder's card, its commitment, the initiator's card, the nonce
    /// and the revealed secret.
    public static func transcriptHash(qrPayload: Data, responderCard: Data, commitment: Data, initiatorCard: Data,
                                      nonce: Data, revealedSecret: Data) -> Data {
        var hash = SHA256()
        hash.update(data: DomainLabel.pairingTranscript)
        hash.update(data: qrPayload)
        hash.update(data: responderCard)
        hash.update(data: commitment)
        hash.update(data: initiatorCard)
        hash.update(data: nonce)
        hash.update(data: revealedSecret)
        return Data(hash.finalize())
    }

    /// The first 4 bytes of HKDF-SHA256 over the pairing secret, with the
    /// transcript hash as salt and `AskKey comparison code v2\0` as info,
    /// read as a big-endian integer modulo 1,000,000.
    public static func comparisonCode(secret: Data, transcriptHash: Data) -> PairingCode {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: transcriptHash,
                                         info: DomainLabel.comparisonCode, outputByteCount: 4)
        let value = key.withUnsafeBytes { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        return PairingCode(value: value % 1_000_000)
    }

    /// The first 16 bytes of SHA-256 over `AskKey pairing id v2\0` and the
    /// transcript hash.
    public static func pairingID(transcriptHash: Data) -> PairingID {
        PairingID(rawValue: Data(SHA256.hash(data: DomainLabel.pairingID + transcriptHash).prefix(16)))!
    }
}
