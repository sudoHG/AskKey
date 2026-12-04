import CryptoKit
import Foundation

/// Revocation and durable writes are serialized. Every in-flight operation captures its generation.
public final class DeviceUpgradeAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var epoch: UInt64 = 0

    public func setAvailable(_ value: Bool) {
        lock.withLock {
            if value != enabled { epoch &+= 1 }
            enabled = value
        }
    }

    func token() throws -> UInt64 {
        try lock.withLock {
            guard enabled else { throw DeviceMessageRefusal.bindingMismatch }
            return epoch
        }
    }

    func checked<T>(_ token: UInt64, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard enabled, token == epoch else { throw DeviceMessageRefusal.bindingMismatch }
            return try body()
        }
    }
}

/// Only the protocol can create this capability. The store checks the predecessor under its writer lock.
public struct VerifiedUpgradeChange: Sendable {
    fileprivate let previous: PairedDevice
    fileprivate let next: PairedDevice
    fileprivate let access: DeviceUpgradeAccess
    fileprivate let epoch: UInt64

    /// The consent that must still belong to the current Mac management session at this write.
    public var macConsentStatement: Data? {
        guard previous.phase == .authorizing, next.phase == .committing, let commit = next.transaction?.commit else { return nil }
        return UpgradeProof.statement(.macOS, transcript: Data(commit.dropFirst(114).prefix(32)))
    }

    public func commit(to current: PairedDeviceList, save: (PairedDeviceList) throws -> Void) throws {
        try access.checked(epoch) {
            guard current.device(previous.deviceID) == previous,
                  current.devices.filter({ $0.pairingID == previous.pairingID }).count == 1 else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            var updated = current
            try updated.apply(.add(next))
            try save(updated)
        }
    }
}

extension DeviceMessenger {
    private func persist(_ next: PairedDevice, after previous: PairedDevice, epoch: UInt64) async throws {
        guard let owner = identity.frozenCard else { throw DeviceIdentityError.unusable }
        _ = try next.validate(owner: owner)
        try await registry.apply(VerifiedUpgradeChange(previous: previous, next: next, access: upgradeAccess, epoch: epoch))
    }

    func receiveUpgrade(_ envelope: DeviceEnvelope, routing: MessageCodec.Routing, now: Date) async throws -> Outcome {
        guard let epoch = try? upgradeAccess.token() else { return .busy }
        do {
            let outcome = try await receiveUpgrade(envelope, routing: routing, now: now, epoch: epoch)
            return try upgradeAccess.checked(epoch) { outcome }
        } catch {
            guard (try? upgradeAccess.token()) == epoch else { return .busy }
            throw error
        }
    }

    private func receiveUpgrade(_ envelope: DeviceEnvelope, routing: MessageCodec.Routing, now: Date, epoch: UInt64) async throws -> Outcome {
        let list = try await registry.list()
        try upgradeAccess.checked(epoch) {}
        guard let entry = list.device(routing.sender), entry.platform != platform, let owner = identity.frozenCard,
              list.devices.filter({ $0.pairingID == entry.pairingID }).count == 1 else { throw DeviceMessageRefusal.unknownSender }
        guard upgradeInFlight.insert(entry.pairingID).inserted else { return .busy }
        defer { upgradeInFlight.remove(entry.pairingID) }
        let kind = routing.kind
        if kind == .cardPublication {
            guard platform == .macOS, entry.phase == .legacy || entry.phase == .offered else { throw DeviceMessageRefusal.unexpectedKind }
            let key = try CardPublication.upgradeKey(identity: identity, peer: entry, phone: entry.deviceID, mac: deviceID)
            let candidate = try CardPublication.open(envelope, recipient: deviceID, sender: entry.deviceID,
                                                      scope: entry.pairingID.rawValue, purpose: 2, key: key, now: now)
            let proof = try UpgradeProof(owner: owner, peer: entry, candidate: candidate)
            var next = entry
            if entry.phase == .legacy {
                next.phase = .offered
                next.transaction = UpgradeTransaction(candidate: candidate.bytes, offer: proof.offer(macNonce: RandomBytes.make(32)))
                try await persist(next, after: entry, epoch: epoch)
            } else if candidate.bytes != entry.transaction?.candidate { throw DeviceMessageRefusal.bindingMismatch }
            try await sendUpgrade(next, owner: owner, epoch: epoch)
            return .processed
        }

        guard (platform == .macOS ? [.upgradeReady, .upgradeAcknowledgement] : [.upgradeOffer, .upgradeCommit]).contains(kind)
        else { throw DeviceMessageRefusal.unexpectedKind }
        let inner = try MessageCodec.open(envelope, routing: routing, ownID: deviceID, identity: identity,
                                          scope: entry.pairingID.rawValue, preSharedKey: nil, now: now)
        let candidate: DeviceCard
        if kind == .upgradeOffer {
            guard [.legacy, .answering, .ready].contains(entry.phase), inner.payload.count == 8748 else { throw DeviceMessageRefusal.bindingMismatch }
            candidate = try DeviceCard(bytes: Data(inner.payload.dropFirst(146).prefix(DeviceCard.byteCount)))
        } else if let saved = entry.transaction {
            candidate = try DeviceCard(bytes: saved.candidate)
        } else {
            guard entry.phase == .active, entry.receipt != nil else { throw DeviceMessageRefusal.bindingMismatch }
            candidate = entry.card
        }
        let proof = try UpgradeProof(owner: owner, peer: entry, candidate: candidate)
        guard inner.hasValidSignature(from: candidate) else { throw DeviceMessageRefusal.badSignature }

        let payload = inner.payload
        var next = entry
        switch kind {
        case .upgradeOffer:
            _ = try proof.checkOffer(payload)
            if let tx = entry.transaction {
                guard tx.offer == payload, tx.candidate == candidate.bytes else { throw DeviceMessageRefusal.bindingMismatch }
            } else {
                next.phase = .answering
                next.legacyPublication = nil
                next.transaction = UpgradeTransaction(candidate: candidate.bytes, offer: payload, phoneNonce: RandomBytes.make(32))
            }
        case .upgradeReady:
            guard [.offered, .authorizing, .committing].contains(entry.phase), var tx = entry.transaction else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            _ = try proof.checkReady(payload, macNonce: proof.checkOffer(tx.offer))
            if let ready = tx.ready {
                guard ready == payload else { throw DeviceMessageRefusal.bindingMismatch }
            } else {
                tx.ready = payload
                tx.outbox = nil
                next.transaction = tx
                next.phase = .authorizing
            }
        case .upgradeCommit:
            let receipt: Data
            if entry.phase == .ready, let tx = entry.transaction, let ready = tx.ready {
                receipt = try proof.base + proof.checkReady(ready, macNonce: proof.checkOffer(tx.offer), phoneNonce: tx.phoneNonce)
            } else if entry.phase == .active, let saved = entry.receipt {
                receipt = saved
            } else { throw DeviceMessageRefusal.bindingMismatch }
            try proof.checkCommit(payload, receipt: receipt)
            next.card = candidate
            next.receipt = receipt
            next.phase = .active
            next.transaction = nil
        case .upgradeAcknowledgement:
            if entry.phase == .active, entry.receipt == payload { return .processed }
            guard entry.phase == .committing, let tx = entry.transaction, let ready = tx.ready, let commit = tx.commit,
                  try payload == proof.base + proof.checkReady(ready, macNonce: proof.checkOffer(tx.offer)) else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            try proof.checkCommit(commit, receipt: payload)
            next.card = candidate
            next.receipt = payload
            next.phase = .active
            next.transaction = nil
        default: throw DeviceMessageRefusal.unexpectedKind
        }
        if next != entry { try await persist(next, after: entry, epoch: epoch) }
        if kind == .upgradeCommit { pendingUpgradeAcknowledgements.insert(entry.pairingID) }
        try await sendUpgrade(next, owner: owner, epoch: epoch, acknowledge: kind == .upgradeCommit)
        return .processed
    }

    public func consentToUpgrade(peer: DeviceID, pairingID: PairingID, reason: String) async throws {
        let epoch = try upgradeAccess.token()
        guard let owner = identity.frozenCard, let entry = try await registry.list().device(peer), entry.pairingID == pairingID,
              var tx = entry.transaction, entry.phase == .answering || entry.phase == .authorizing,
              upgradeInFlight.insert(pairingID).inserted else { throw DeviceMessageRefusal.bindingMismatch }
        defer { upgradeInFlight.remove(pairingID) }
        let proof = try UpgradeProof(owner: owner, peer: entry, candidate: DeviceCard(bytes: tx.candidate))
        let m = try proof.checkOffer(tx.offer)
        let t: Data
        if entry.phase == .answering, platform == .iOS, let p = tx.phoneNonce { t = proof.transcript(macNonce: m, phoneNonce: p) }
        else if entry.phase == .authorizing, platform == .macOS, let ready = tx.ready { t = try proof.checkReady(ready, macNonce: m) }
        else { throw DeviceMessageRefusal.bindingMismatch }
        let signature = try await identity.signWithApprovalKey(UpgradeProof.statement(platform, transcript: t), reason: reason)
        guard proof.verify(signature, role: platform, transcript: t) else { throw DeviceMessageRefusal.badSignature }
        var next = entry
        if let p = tx.phoneNonce {
            tx.ready = proof.base + m + p + t + signature
            next.phase = .ready
        } else {
            tx.commit = proof.base + t + signature
            next.phase = .committing
        }
        tx.outbox = nil
        next.transaction = tx
        try await persist(next, after: entry, epoch: epoch)
        try await sendUpgrade(next, owner: owner, epoch: epoch)
    }

    func retryUpgrades() async {
        let pending = pendingUpgradeAcknowledgements
        guard let owner = identity.frozenCard, let epoch = try? upgradeAccess.token(), let list = try? await registry.list() else { return }
        let activeReceipts = list.devices.compactMap { $0.receipt == nil ? nil : $0.pairingID }
        pendingUpgradeAcknowledgements.subtract(pending.subtracting(activeReceipts))
        for entry in list.devices where entry.platform != platform {
            let acknowledge = pendingUpgradeAcknowledgements.contains(entry.pairingID)
            guard entry.phase != .active || acknowledge else { continue }
            guard list.devices.filter({ $0.pairingID == entry.pairingID }).count == 1,
                  upgradeInFlight.insert(entry.pairingID).inserted else { continue }
            defer { upgradeInFlight.remove(entry.pairingID) }
            try? await sendUpgrade(entry, owner: owner, epoch: epoch, acknowledge: acknowledge)
        }
    }

    public var hasPendingUpgradeAcknowledgements: Bool { !pendingUpgradeAcknowledgements.isEmpty }

    private func sendUpgrade(_ entry: PairedDevice, owner: DeviceCard, epoch: UInt64, acknowledge: Bool = false) async throws {
        let now = clock.now()
        guard upgradeRetry[entry.pairingID].map({ $0 > now }) != true else { return }
        let sent = UnixTime.seconds(now)
        let envelope: DeviceEnvelope
        var expected = entry
        if platform == .iOS, entry.phase == .legacy {
            if let saved = entry.legacyPublication, saved.expiresAt > now {
                envelope = saved
            } else {
                let key = try CardPublication.upgradeKey(identity: identity, peer: entry, phone: deviceID, mac: entry.deviceID)
                envelope = try CardPublication.seal(card: owner, to: entry.deviceID, id: .random(), scope: entry.pairingID.rawValue,
                                                    purpose: 2, key: key, sentAt: sent, expiresAt: sent + 600)
                expected.legacyPublication = envelope
                try await persist(expected, after: entry, epoch: epoch)
            }
        } else if acknowledge, entry.phase == .active, let receipt = entry.receipt {
            envelope = try MessageCodec.seal(kind: .upgradeAcknowledgement, payload: receipt, identity: identity, to: entry.card,
                                             scope: entry.pairingID.rawValue, preSharedKey: nil, sentAt: sent, expiresAt: sent + 600).envelope
        } else if var tx = entry.transaction {
            let payload: Data
            let kind: MessageKind
            switch entry.phase {
            case .offered: (kind, payload) = (.upgradeOffer, tx.offer)
            case .ready:
                guard let ready = tx.ready else { throw DeviceMessageRefusal.malformed }
                (kind, payload) = (.upgradeReady, ready)
            case .committing:
                guard let commit = tx.commit else { throw DeviceMessageRefusal.malformed }
                (kind, payload) = (.upgradeCommit, commit)
            default: return
            }
            if let saved = tx.outbox, saved.expiresAt > now {
                envelope = saved
            } else {
                envelope = try MessageCodec.seal(kind: kind, payload: payload, identity: identity, to: DeviceCard(bytes: tx.candidate),
                                                 scope: entry.pairingID.rawValue, preSharedKey: nil, sentAt: sent, expiresAt: sent + 600).envelope
                tx.outbox = envelope
                expected.transaction = tx
                try await persist(expected, after: entry, epoch: epoch)
            }
        } else { return }
        guard try await registry.list().device(entry.deviceID) == expected, try upgradeAccess.token() == epoch else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        upgradeRetry[entry.pairingID] = now.addingTimeInterval(30)
        do {
            try await transport.send(envelope)
            if acknowledge { pendingUpgradeAcknowledgements.remove(entry.pairingID) }
        } catch DeviceTransportError.rateLimited(let wait) {
            upgradeRetry[entry.pairingID] = now.addingTimeInterval(max(wait ?? 30, 30))
            throw DeviceTransportError.rateLimited(retryAfter: wait)
        }
    }
}
