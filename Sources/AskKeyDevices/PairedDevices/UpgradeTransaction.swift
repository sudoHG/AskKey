import CryptoKit
import Foundation

/// Where an existing pairing stands in its one-time automatic upgrade (ADR 0015).
/// The Mac passes through `offered` and `committing`, the iPhone through `ready`.
public enum UpgradePhase: String, Codable, Sendable {
    case legacy, offered, ready, committing, active
}

struct UpgradeTransaction: Hashable, Sendable, Codable {
    let candidate: Data
    let offer: Data
    var phoneNonce: Data?
    var ready: Data?
    var commit: Data?
    var outbox: DeviceEnvelope?
}

/// All durable proof validation uses the original pins and exact signed candidate bytes.
/// The sealed message that carries each step is signed by the sender's pinned P-256
/// message key and its new ML-DSA message key; the steps carry no other signature.
struct UpgradeProof {
    static let readyCount = 210
    static let commitCount = 146

    let base: Data
    let mac: DeviceCard
    let phone: DeviceCard

    init(owner: DeviceCard, peer: PairedDevice, candidate: DeviceCard) throws {
        guard owner.isHybrid, candidate.isHybrid, owner.platform != candidate.platform,
              candidate.platform == peer.platform, peer.card.curveKeys == candidate.curveKeys,
              owner.compressedPublicKeys.isDisjoint(with: candidate.compressedPublicKeys) else { throw DeviceMessageRefusal.keyConflict }
        mac = owner.platform == .macOS ? owner : candidate
        phone = owner.platform == .iOS ? owner : candidate
        base = Data([1, 2]) + peer.pairingID.rawValue + mac.deviceID.rawValue + phone.deviceID.rawValue
            + Self.hash(mac.curveKeys) + Self.hash(phone.curveKeys)
    }

    static func hash(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    func offer(macNonce: Data) -> Data { base + macNonce + mac.bytes + Self.hash(phone.bytes) }

    func transcript(macNonce: Data, phoneNonce: Data) -> Data {
        Self.transcript(base: base, macNonce: macNonce, phoneNonce: phoneNonce, macCard: mac.bytes, phoneCard: phone.bytes)
    }

    static func transcript(base: Data, macNonce: Data, phoneNonce: Data, macCard: Data, phoneCard: Data) -> Data {
        hash(DomainLabel.v2("upgrade transcript") + base + macNonce + phoneNonce + hash(macCard) + hash(phoneCard))
    }

    /// `B ‖ m ‖ p ‖ T`.
    func ready(macNonce: Data, phoneNonce: Data) -> Data {
        base + macNonce + phoneNonce + transcript(macNonce: macNonce, phoneNonce: phoneNonce)
    }

    func checkOffer(_ offer: Data) throws -> Data {
        guard offer.count == 8748 else { throw DeviceMessageRefusal.malformed }
        let nonce = Data(offer.dropFirst(114).prefix(32))
        guard offer == self.offer(macNonce: nonce) else { throw DeviceMessageRefusal.bindingMismatch }
        return nonce
    }

    /// Returns the transcript `T` of a Ready that answers this offer's nonce.
    func checkReady(_ ready: Data, macNonce: Data, phoneNonce: Data? = nil) throws -> Data {
        guard ready.count == Self.readyCount else { throw DeviceMessageRefusal.malformed }
        let nonce = Data(ready.dropFirst(146).prefix(32))
        guard phoneNonce == nil || phoneNonce == nonce, ready == self.ready(macNonce: macNonce, phoneNonce: nonce) else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        return Data(ready.suffix(32))
    }

    /// A Commit and an acknowledgement both carry exactly the receipt `B ‖ T`.
    func checkCommit(_ commit: Data, receipt: Data) throws {
        guard commit.count == Self.commitCount, receipt.count == Self.commitCount, receipt.prefix(114) == base,
              commit == receipt else { throw DeviceMessageRefusal.bindingMismatch }
    }
}

extension PairedDevice {
    func validate(owner: DeviceCard) throws -> Set<Data> {
        guard (phase == .legacy || owner.platform != platform), owner.compressedPublicKeys.isDisjoint(with: card.compressedPublicKeys),
              card.isHybrid == (phase == .active) else { throw PairedDeviceListError.malformed }
        if let publication = legacyPublication {
            guard phase == .legacy, platform == .macOS, owner.platform == .iOS,
                  let route = try? MessageCodec.routing(of: publication, ownID: deviceID, now: publication.sentAt),
                  route.kind == .cardPublication, route.sender == owner.deviceID else { throw PairedDeviceListError.malformed }
        }
        if let acknowledgement {
            guard owner.platform == .iOS, phase == .active, receipt != nil,
                  let route = try? MessageCodec.routing(of: acknowledgement, ownID: deviceID, now: acknowledgement.sentAt),
                  route.kind == .upgradeAcknowledgement, route.sender == owner.deviceID,
                  acknowledgement.body.count == 4613 + 146 else { throw PairedDeviceListError.malformed }
        }
        guard let transaction else {
            guard phase == .active || phase == .legacy else { throw PairedDeviceListError.malformed }
            if let receipt {
                let proof = try UpgradeProof(owner: owner, peer: self, candidate: card)
                guard receipt.count == 146, receipt.prefix(114) == proof.base else { throw PairedDeviceListError.malformed }
            }
            return card.compressedPublicKeys
        }
        guard receipt == nil, phase != .active, phase != .legacy else { throw PairedDeviceListError.malformed }
        let candidate = try DeviceCard(bytes: transaction.candidate)
        let proof = try UpgradeProof(owner: owner, peer: self, candidate: candidate)
        let m = try proof.checkOffer(transaction.offer)
        let phone = phase == .ready
        guard phone == (owner.platform == .iOS),
              phone ? transaction.phoneNonce?.count == 32 : transaction.phoneNonce == nil,
              (transaction.ready != nil) == (phase != .offered),
              (transaction.commit != nil) == (phase == .committing) else { throw PairedDeviceListError.malformed }
        if let ready = transaction.ready {
            let t = try proof.checkReady(ready, macNonce: m, phoneNonce: transaction.phoneNonce)
            if let commit = transaction.commit { try proof.checkCommit(commit, receipt: proof.base + t) }
        }
        if let outbox = transaction.outbox {
            let kind: MessageKind? = [.offered: .upgradeOffer, .ready: .upgradeReady, .committing: .upgradeCommit][phase]
            let payload = [UpgradePhase.offered: 8748, .ready: UpgradeProof.readyCount, .committing: UpgradeProof.commitCount][phase]
            guard let kind, let payload, outbox.kind == Int64(kind.rawValue), outbox.recordType == .quiet,
                  outbox.sender == owner.deviceID.text, outbox.recipient == deviceID.text,
                  MessageID(text: outbox.recordName) != nil, outbox.body.first == 2, outbox.body.count == 4613 + payload,
                  UnixTime.exactSeconds(outbox.sentAt) != nil, UnixTime.exactSeconds(outbox.expiresAt) != nil,
                  (1...600).contains(outbox.expiresAt.timeIntervalSince(outbox.sentAt)) else { throw PairedDeviceListError.malformed }
        }
        return candidate.compressedPublicKeys
    }

    /// A build before the automatic upgrade stored the steps that waited for a person's consent, and
    /// appended approval signatures to Ready and Commit. Their message signatures verified when they
    /// arrived, which is all the automatic upgrade asks of them. Finish the waiting step and drop the
    /// signatures with any envelope that carried them. `waitingForConsent` marks the two retired phases.
    mutating func finishPreReleaseConsent(owner: DeviceCard, waitingForConsent: Bool) throws -> Bool {
        guard var tx = transaction else {
            if waitingForConsent { throw PairedDeviceListError.malformed }
            return false
        }
        let signatures = 3373
        var changed = waitingForConsent
        if let ready = tx.ready, ready.count == UpgradeProof.readyCount + signatures {
            tx.ready = Data(ready.prefix(UpgradeProof.readyCount))
            changed = true
        }
        if let commit = tx.commit, commit.count == UpgradeProof.commitCount + signatures {
            tx.commit = Data(commit.prefix(UpgradeProof.commitCount))
            changed = true
        }
        guard changed else { return false }
        if waitingForConsent {
            let proof = try UpgradeProof(owner: owner, peer: self, candidate: DeviceCard(bytes: tx.candidate))
            if phase == .ready, tx.ready == nil, let p = tx.phoneNonce {
                tx.ready = try proof.ready(macNonce: proof.checkOffer(tx.offer), phoneNonce: p)
            } else if phase == .committing, tx.commit == nil, let ready = tx.ready {
                tx.commit = proof.base + ready.suffix(32)
            } else {
                throw PairedDeviceListError.malformed
            }
        }
        tx.outbox = nil
        transaction = tx
        return true
    }
}
