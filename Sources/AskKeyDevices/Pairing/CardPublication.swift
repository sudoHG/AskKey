import CryptoKit
import Foundation

/// Kind 15 has no signed inner message. Its only plaintext is a signed public card.
enum CardPublicationError: Error { case collision }

enum CardPublication {
    static let bodySize = 8599
    static func qrKey(_ qr: PairingQRPayload) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: qr.secret), salt: qr.sessionID.rawValue,
                               info: DomainLabel.v2("QR card publication"), outputByteCount: 32)
    }

    static func upgradeKey(identity: any DeviceIdentity, peer: PairedDevice, phone: DeviceID, mac: DeviceID) throws -> SymmetricKey {
        try identity.publicationKey(peer: peer.card.agreementPublicKey, salt: peer.pairingID.rawValue,
                                    info: DomainLabel.v2("upgrade card publication") + phone.rawValue + mac.rawValue)
    }

    static func seal(card: DeviceCard, to recipient: DeviceID, id: MessageID, scope: Data, purpose: UInt8,
                     key: SymmetricKey, sentAt: Int64, expiresAt: Int64) throws -> DeviceEnvelope {
        let header = MessageCodec.header(kind: .cardPublication, sender: card.deviceID, recipient: recipient,
                                         messageID: id, sentAt: sentAt, expiresAt: expiresAt)
        let aad = DomainLabel.v2("card publication") + [purpose] + header + scope
        guard card.isHybrid, let box = try AES.GCM.seal(card.bytes, using: key, authenticating: aad).combined
        else { throw DeviceMessageRefusal.malformed }
        return DeviceEnvelope(recordType: .quiet, recordName: id.text, sender: card.deviceID.text, recipient: recipient.text,
                              kind: 15, sentAt: UnixTime.date(sentAt), expiresAt: UnixTime.date(expiresAt), body: Data([2]) + box)
    }

    static func open(_ envelope: DeviceEnvelope, recipient: DeviceID, sender: DeviceID, scope: Data, purpose: UInt8,
                     key: SymmetricKey, now: Date) throws -> DeviceCard {
        let route = try MessageCodec.routing(of: envelope, ownID: recipient, now: now)
        guard route.kind == .cardPublication, route.sender == sender else {
            throw DeviceMessageRefusal.malformed
        }
        let header = MessageCodec.header(kind: .cardPublication, sender: sender, recipient: recipient, messageID: route.messageID,
                                         sentAt: route.sentAt, expiresAt: route.expiresAt)
        let aad = DomainLabel.v2("card publication") + [purpose] + header + scope
        guard let box = try? AES.GCM.SealedBox(combined: envelope.body.dropFirst()),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: aad) else {
            throw DeviceMessageRefusal.decryptionFailed
        }
        guard let card = try? DeviceCard(bytes: plaintext) else { throw DeviceMessageRefusal.malformed }
        guard card.deviceID == sender else { throw DeviceMessageRefusal.bindingMismatch }
        return card
    }

    static func openQR(_ envelope: DeviceEnvelope, qr: PairingQRPayload, now: Date) throws -> DeviceCard {
        guard envelope.recordName == qr.sessionID.description, envelope.expiresAt == qr.qrExpiry else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        let card = try open(envelope, recipient: qr.initiatorID, sender: qr.initiatorID, scope: qr.sessionID.rawValue,
                            purpose: 1, key: qrKey(qr), now: now)
        guard card.platform == .macOS, PairingQRPayload.commitment(to: card.bytes) == qr.cardCommitment else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        return card
    }
}
