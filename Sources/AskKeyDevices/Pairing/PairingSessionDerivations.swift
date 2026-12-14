import Foundation

/// What every ADR 0015 pairing session derives the same way from its QR payload and its device's
/// identity: session messages sealed under the QR secret that never outlive the session, the
/// key-conflict rule, and the refusal a payload error maps to. `PairingSession` (phone pairing)
/// and `SyncEnrollmentSession` (credential-sync spec → Enrollment pairing) share them.
protocol PairingSessionDerivations {
    /// ADR 0015's 105-byte QR payload: the session ID, the QR secret and its expiry.
    var qr: PairingQRPayload { get }
    /// The QR expiry plus 5 minutes.
    var expiry: Date { get }
    var identity: any DeviceIdentity { get }
}

extension PairingSessionDerivations {
    /// Cards whose keys equal this device's own or another entry's are refused.
    func conflicts(_ card: DeviceCard, list: PairedDeviceList) -> Bool {
        !card.compressedPublicKeys.isDisjoint(with: identity.compressedPublicKeys)
            || list.devices.contains { $0.deviceID != card.deviceID && !$0.pinnedKeys.isDisjoint(with: card.compressedPublicKeys) }
    }

    /// Seals a session message that expires with the session, and never
    /// lives longer than a pairing message may. Nil once the session expired.
    func seal(_ kind: MessageKind, _ payload: Data, to card: DeviceCard,
              now: Date) throws -> MessageCodec.Sealed? {
        let sentAt = UnixTime.seconds(now)
        let expiresAt = min(UnixTime.seconds(expiry), sentAt + Int64(MessageKind.pairingLifetime))
        guard expiresAt > sentAt else { return nil }
        return try MessageCodec.seal(kind: kind, payload: payload, identity: identity, to: card,
                                     scope: qr.sessionID.rawValue, preSharedKey: qr.preSharedKey,
                                     sentAt: sentAt, expiresAt: expiresAt)
    }

    static func refusal(_ error: Error) -> DeviceMessageRefusal {
        error as? DeviceMessageRefusal ?? .malformed
    }
}
