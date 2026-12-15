import CryptoKit
import Foundation

/// The signed inner message (ADR 0015).
///
///     version (1) || kind (1) || sender ID (16) || recipient ID (16) || message ID (16)
///     || sent time (8) || expiry time (8) || payload length (4) || payload
///     || ECDSA and ML-DSA signatures over the v2 message label and every preceding byte
struct InnerMessage {
    static let version: UInt8 = 2
    static let maximumPayloadByteCount = 16 * 1024

    let kind: MessageKind
    let sender: DeviceID
    let recipient: DeviceID
    let messageID: MessageID
    let sentAt: Int64
    let expiresAt: Int64
    let payload: Data
    /// The exact bytes, signature included.
    let bytes: Data

    static func make(kind: MessageKind, sender: DeviceID, recipient: DeviceID, messageID: MessageID,
                     sentAt: Int64, expiresAt: Int64, payload: Data, identity: any DeviceIdentity) throws -> InnerMessage {
        guard payload.count <= maximumPayloadByteCount else { throw MalformedEncoding() }
        var writer = ByteWriter()
        writer.append(version)
        writer.append(kind.rawValue)
        writer.append(sender.rawValue)
        writer.append(recipient.rawValue)
        writer.append(messageID.rawValue)
        writer.appendTime(sentAt)
        writer.appendTime(expiresAt)
        writer.appendLengthPrefixed(payload)
        writer.append(try identity.signWithMessageKey(DomainLabel.message + writer.data))
        return try InnerMessage(parsing: writer.data)
    }

    /// Parses the layout strictly. The signature is verified separately,
    /// once the sender's key is known.
    init(parsing bytes: Data) throws {
        var reader = ByteReader(bytes)
        guard try reader.readByte() == Self.version,
              let kind = MessageKind(rawValue: try reader.readByte()),
              let sender = DeviceID(rawValue: try reader.readBytes(16)),
              let recipient = DeviceID(rawValue: try reader.readBytes(16)),
              let messageID = MessageID(rawValue: try reader.readBytes(16)) else {
            throw MalformedEncoding()
        }
        let sentAt = try reader.readTime()
        let expiresAt = try reader.readTime()
        let payload = try reader.readLengthPrefixed(maximumCount: Self.maximumPayloadByteCount)
        _ = try reader.readBytes(HybridSignature.byteCount)
        try reader.finish()
        self.kind = kind
        self.sender = sender
        self.recipient = recipient
        self.messageID = messageID
        self.sentAt = sentAt
        self.expiresAt = expiresAt
        self.payload = payload
        self.bytes = Data(bytes)
    }

    /// Verifies the exact received bytes; nothing is re-serialized.
    func hasValidSignature(from card: DeviceCard) -> Bool {
        HybridSignature.verify(Data(bytes.suffix(HybridSignature.byteCount)),
                               data: DomainLabel.message + bytes.dropLast(HybridSignature.byteCount),
                               curve: card.messagePublicKey, lattice: card.latticeKeys?.message)
    }

    /// SHA-256 over the exact bytes, signature included.
    var digest: Data { Data(SHA256.hash(data: bytes)) }
}

/// Seals v2 messages using an ML-KEM-768-derived PSK and P-256 HPKE.
enum MessageCodec {
    static let bodyVersion: UInt8 = 2
    static let maximumBodySize = 20_997
    static let ciphersuite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static let allowedClockSkew: Int64 = 5 * 60

    static func header(kind: MessageKind, sender: DeviceID, recipient: DeviceID, messageID: MessageID,
                       sentAt: Int64, expiresAt: Int64) -> Data {
        var writer = ByteWriter()
        writer.append(2)
        writer.append(kind.rawValue)
        writer.append(sender.rawValue)
        writer.append(recipient.rawValue)
        writer.append(messageID.rawValue)
        writer.appendTime(sentAt)
        writer.appendTime(expiresAt)
        return writer.data
    }

    static func parameters(header: Data, scope: Data, curve: Data, lattice: Data, encapsulation: Data,
                           secret: SymmetricKey, pairingSalt: HPKEPreSharedKey?) -> (Data, HPKEPreSharedKey) {
        let context = header + scope + Data(SHA256.hash(data: curve + lattice + encapsulation))
        let salt = pairingSalt?.key.withUnsafeBytes { Data($0) } ?? Data()
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt,
                                         info: DomainLabel.v2("ML-KEM psk") + context, outputByteCount: 32)
        return (DomainLabel.hpkeInfo + context, HPKEPreSharedKey(key: key, identifier: DomainLabel.v2("HPKE psk id") + context))
    }

    struct Sealed {
        let envelope: DeviceEnvelope
        let inner: InnerMessage
    }

    static func seal(kind: MessageKind, payload: Data, identity: any DeviceIdentity, to card: DeviceCard,
                     scope: Data, preSharedKey: HPKEPreSharedKey?, sentAt: Int64, expiresAt: Int64,
                     messageID: MessageID = .random()) throws -> Sealed {
        guard #available(macOS 26, iOS 26, *), kind != .cardPublication, scope.count == 16,
              kind.isPairing == (preSharedKey != nil), preSharedKey == nil || preSharedKey?.identifier == scope,
              let lattice = card.latticeKeys?.recipient,
              let recipientKey = MLKEMKeyValidation.publicKey(lattice) else { throw DeviceMessageRefusal.malformed }
        let sender = identity.deviceID
        let recipient = card.deviceID
        let inner = try InnerMessage.make(kind: kind, sender: sender, recipient: recipient, messageID: messageID,
                                          sentAt: sentAt, expiresAt: expiresAt, payload: payload, identity: identity)
        let kem = try recipientKey.encapsulate()
        let (info, psk) = parameters(header: inner.bytes.prefix(66), scope: scope,
                                     curve: card.agreementPublicKey.compressedRepresentation, lattice: lattice,
                                     encapsulation: kem.encapsulated, secret: kem.sharedSecret, pairingSalt: preSharedKey)
        var context = try HPKE.Sender(recipientKey: card.agreementPublicKey, ciphersuite: ciphersuite, info: info,
                                      presharedKey: psk.key, presharedKeyIdentifier: psk.identifier)
        let ciphertext = try context.seal(inner.bytes)
        let envelope = DeviceEnvelope(
            recordType: kind.recordType, recordName: messageID.text, sender: sender.text, recipient: recipient.text,
            kind: Int64(kind.rawValue), sentAt: UnixTime.date(sentAt), expiresAt: UnixTime.date(expiresAt),
            body: Data([bodyVersion]) + kem.encapsulated + context.encapsulatedKey + ciphertext
        )
        return Sealed(envelope: envelope, inner: inner)
    }

    /// The plaintext routing hints, parsed canonically.
    struct Routing {
        let kind: MessageKind
        let sender: DeviceID
        let messageID: MessageID
        let sentAt: Int64
        let expiresAt: Int64
    }

    /// Checks the plaintext fields that need no key: a known kind, the record
    /// type for that kind, this device as recipient, canonical IDs and times,
    /// and an expiry that has not passed.
    static func routing(of envelope: DeviceEnvelope, ownID: DeviceID, now: Date) throws -> Routing {
        guard let rawKind = UInt8(exactly: envelope.kind), let kind = MessageKind(rawValue: rawKind) else {
            throw DeviceMessageRefusal.unknownKind
        }
        guard envelope.recordType == kind.recordType else { throw DeviceMessageRefusal.recordTypeMismatch }
        guard DeviceID(text: envelope.recipient) == ownID else { throw DeviceMessageRefusal.wrongRecipient }
        guard let sender = DeviceID(text: envelope.sender), let messageID = MessageID(text: envelope.recordName),
              let sentAt = UnixTime.exactSeconds(envelope.sentAt),
              let expiresAt = UnixTime.exactSeconds(envelope.expiresAt) else {
            throw DeviceMessageRefusal.malformed
        }
        guard expiresAt > UnixTime.seconds(now) else { throw DeviceMessageRefusal.expired }
        guard sentAt <= UnixTime.seconds(now) + allowedClockSkew else { throw DeviceMessageRefusal.sentInFuture }
        guard expiresAt > sentAt, TimeInterval(expiresAt - sentAt) <= kind.maximumLifetime else {
            throw DeviceMessageRefusal.lifetimeTooLong
        }
        guard envelope.body.first == bodyVersion, envelope.body.count <= maximumBodySize else { throw DeviceMessageRefusal.malformed }
        if kind == .cardPublication, envelope.body.count != CardPublication.bodySize { throw DeviceMessageRefusal.malformed }
        return Routing(kind: kind, sender: sender, messageID: messageID, sentAt: sentAt, expiresAt: expiresAt)
    }

    /// Decrypts the body with the HPKE info built from the plaintext sender
    /// and recipient, parses the inner message, and refuses any signed field
    /// that differs from the plaintext one and any time outside the kind's
    /// rules. Throws `DeviceMessageRefusal`, or `DeviceIdentityError` when
    /// this device's own key no longer works.
    static func open(_ envelope: DeviceEnvelope, routing: Routing, ownID: DeviceID, identity: any DeviceIdentity,
                     scope: Data, preSharedKey: HPKEPreSharedKey?, now: Date) throws -> InnerMessage {
        guard routing.kind != .cardPublication, scope.count == 16, routing.kind.isPairing == (preSharedKey != nil),
              preSharedKey == nil || preSharedKey?.identifier == scope,
              let lattice = identity.latticeKeys?.recipient,
              (4613...maximumBodySize).contains(envelope.body.count) else { throw DeviceMessageRefusal.malformed }
        var reader = ByteReader(envelope.body)
        let encapsulatedKey: Data
        let encapsulation: Data
        let ciphertext: Data
        do {
            guard try reader.readByte() == bodyVersion else { throw MalformedEncoding() }
            encapsulation = try reader.readBytes(1088)
            encapsulatedKey = try reader.readBytes(65)
            guard encapsulatedKey.first == 4,
                  try P256.KeyAgreement.PublicKey(x963Representation: encapsulatedKey).x963Representation == encapsulatedKey
            else { throw MalformedEncoding() }
            ciphertext = reader.readRemaining()
        } catch { throw DeviceMessageRefusal.malformed }
        let plaintext: Data
        do {
            let header = header(kind: routing.kind, sender: routing.sender, recipient: ownID, messageID: routing.messageID,
                                sentAt: routing.sentAt, expiresAt: routing.expiresAt)
            let (info, psk) = try parameters(header: header, scope: scope, curve: identity.agreementPublicKey.compressedRepresentation,
                                             lattice: lattice, encapsulation: encapsulation,
                                             secret: identity.decapsulate(encapsulation), pairingSalt: preSharedKey)
            plaintext = try identity.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: psk)
        } catch let error as DeviceIdentityError {
            throw error
        } catch {
            throw DeviceMessageRefusal.decryptionFailed
        }
        guard let inner = try? InnerMessage(parsing: plaintext) else { throw DeviceMessageRefusal.malformed }
        guard inner.kind == routing.kind, inner.sender == routing.sender, inner.recipient == ownID,
              inner.messageID == routing.messageID, inner.sentAt == routing.sentAt,
              inner.expiresAt == routing.expiresAt else {
            throw DeviceMessageRefusal.routingMismatch
        }
        let nowSeconds = UnixTime.seconds(now)
        guard inner.expiresAt > nowSeconds else { throw DeviceMessageRefusal.expired }
        guard inner.sentAt <= nowSeconds + allowedClockSkew else { throw DeviceMessageRefusal.sentInFuture }
        guard inner.expiresAt > inner.sentAt else { throw DeviceMessageRefusal.malformed }
        guard TimeInterval(inner.expiresAt - inner.sentAt) <= inner.kind.maximumLifetime else {
            throw DeviceMessageRefusal.lifetimeTooLong
        }
        return inner
    }
}
