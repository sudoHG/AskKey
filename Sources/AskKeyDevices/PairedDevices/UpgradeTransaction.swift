import CryptoKit
import Foundation

public enum UpgradePhase: String, Codable, Sendable {
    case legacy, offered, answering, ready, authorizing, committing, active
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
struct UpgradeProof {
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

    static func statement(_ role: DevicePlatform, transcript: Data) -> Data {
        DomainLabel.v2("upgrade consent") + [role.rawValue] + transcript
    }

    func verify(_ signature: Data, role: DevicePlatform, transcript: Data) -> Bool {
        let card = role == .macOS ? mac : phone
        return HybridSignature.verify(signature, data: Self.statement(role, transcript: transcript),
                                      curve: card.approvalPublicKey, lattice: card.latticeKeys?.approval)
    }

    func checkOffer(_ offer: Data) throws -> Data {
        guard offer.count == 8748 else { throw DeviceMessageRefusal.malformed }
        let nonce = Data(offer.dropFirst(114).prefix(32))
        guard offer == self.offer(macNonce: nonce) else { throw DeviceMessageRefusal.bindingMismatch }
        return nonce
    }

    func checkReady(_ ready: Data, macNonce: Data, phoneNonce: Data? = nil) throws -> Data {
        guard ready.count == 3583 else { throw DeviceMessageRefusal.malformed }
        let nonce = Data(ready.dropFirst(146).prefix(32))
        let t = transcript(macNonce: macNonce, phoneNonce: nonce)
        guard phoneNonce == nil || phoneNonce == nonce, ready.dropLast(3373) == base + macNonce + nonce + t,
              verify(Data(ready.suffix(3373)), role: .iOS, transcript: t) else { throw DeviceMessageRefusal.badSignature }
        return t
    }

    func checkCommit(_ commit: Data, receipt: Data) throws {
        guard commit.count == 3519, receipt.count == 146, receipt.prefix(114) == base,
              commit.dropLast(3373) == receipt,
              verify(Data(commit.suffix(3373)), role: .macOS, transcript: Data(receipt.suffix(32))) else {
            throw DeviceMessageRefusal.badSignature
        }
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
        let phone = phase == .answering || phase == .ready
        guard phone == (owner.platform == .iOS),
              phone ? transaction.phoneNonce?.count == 32 : transaction.phoneNonce == nil,
              (transaction.ready != nil) == [.ready, .authorizing, .committing].contains(phase),
              (transaction.commit != nil) == (phase == .committing) else { throw PairedDeviceListError.malformed }
        if let ready = transaction.ready {
            let t = try proof.checkReady(ready, macNonce: m, phoneNonce: transaction.phoneNonce)
            if let commit = transaction.commit { try proof.checkCommit(commit, receipt: proof.base + t) }
        }
        if let outbox = transaction.outbox {
            let kind: MessageKind? = [.offered: .upgradeOffer, .ready: .upgradeReady, .committing: .upgradeCommit][phase]
            guard let kind, outbox.kind == Int64(kind.rawValue), outbox.recordType == .quiet,
                  outbox.sender == owner.deviceID.text, outbox.recipient == deviceID.text,
                  MessageID(text: outbox.recordName) != nil, outbox.body.first == 2,
                  outbox.body.count == 4613 + (phase == .offered ? 8748 : phase == .ready ? 3583 : 3519),
                  UnixTime.exactSeconds(outbox.sentAt) != nil, UnixTime.exactSeconds(outbox.expiresAt) != nil,
                  (1...600).contains(outbox.expiresAt.timeIntervalSince(outbox.sentAt)) else { throw PairedDeviceListError.malformed }
        }
        return candidate.compressedPublicKeys
    }
}
