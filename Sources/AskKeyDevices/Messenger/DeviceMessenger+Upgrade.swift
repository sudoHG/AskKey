import CryptoKit
import Foundation

/// Revocation and durable writes are serialized. Every in-flight operation captures its generation.
public final class DeviceUpgradeAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var epoch: UInt64 = 0

    var generation: UInt64 { lock.withLock { epoch } }

    func withGeneration<T>(_ generation: UInt64, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard epoch == generation else { throw DeviceMessageRefusal.bindingMismatch }
            return try body()
        }
    }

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
    fileprivate let permit: DeviceSendPermit

    /// The consent that must still belong to the current Mac management session at this write.
    public var macConsentStatement: Data? {
        guard previous.phase == .authorizing, next.phase == .committing, let commit = next.transaction?.commit else { return nil }
        return UpgradeProof.statement(.macOS, transcript: Data(commit.dropFirst(114).prefix(32)))
    }

    public func commit(to current: PairedDeviceList, save: (PairedDeviceList) throws -> Void) throws {
        try DeviceSendPermit.submit(with: permit) {
            guard current.device(previous.deviceID) == previous,
                  current.devices.filter({ $0.pairingID == previous.pairingID }).count == 1 else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            var updated = current
            do { try updated.apply(.add(next)) }
            catch PairedDeviceListError.keyConflict { throw DeviceMessageRefusal.keyConflict }
            try save(updated)
        }
    }
}

extension DeviceMessenger {
    private func persist(_ next: PairedDevice, after previous: PairedDevice, epoch: UInt64) async throws {
        guard let owner = identity.frozenCard else { throw DeviceIdentityError.unusable }
        _ = try next.validate(owner: owner)
        let permit = try registerUpgradePermit(for: next.deviceID, epoch: epoch)
        defer { releaseUpgradePermit(permit, for: next.deviceID) }
        try await registry.apply(VerifiedUpgradeChange(previous: previous, next: next, permit: permit))
    }

    private func registerUpgradePermit(for peer: DeviceID, epoch: UInt64) throws -> DeviceSendPermit {
        guard changingPeers[peer] == nil else { throw DeviceMessageRefusal.bindingMismatch }
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch)
        sendPermits.updateValue(permit, forKey: peer)?.invalidate()
        return permit
    }

    private func releaseUpgradePermit(_ permit: DeviceSendPermit, for peer: DeviceID) {
        if sendPermits[peer] === permit { sendPermits[peer] = nil }
    }

    func receiveUpgrade(_ envelope: DeviceEnvelope, routing: MessageCodec.Routing, now: Date, fetchedUnder epoch: UInt64) async throws -> Outcome {
        guard (try? upgradeAccess.token()) == epoch else { return .busy }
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
            next.acknowledgementPending = true
            if next.acknowledgement.map({ $0.expiresAt > now }) != true {
                next.acknowledgement = try sealAcknowledgement(receipt, to: next, now: now)
            }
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
        try await sendUpgrade(next, owner: owner, epoch: epoch)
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

    func retryUpgrades() async throws {
        guard let owner = identity.frozenCard, let epoch = try? upgradeAccess.token(), let list = try? await registry.list() else { return }

        for entry in list.devices where entry.platform != platform {
            guard entry.phase != .active || entry.owesAcknowledgement(on: platform) else { continue }
            guard upgradeRetryTasks[entry.pairingID] == nil,
                  list.devices.filter({ $0.pairingID == entry.pairingID }).count == 1,
                  upgradeInFlight.insert(entry.pairingID).inserted else { continue }
            defer { upgradeInFlight.remove(entry.pairingID) }
            do { try await sendUpgrade(entry, owner: owner, epoch: epoch, retry: true) }
            catch let error as DeviceIdentityError where error == .unusable || error == .secureEnclaveUnavailable { throw error }
            catch { continue }
        }
    }

    private func sealAcknowledgement(_ receipt: Data, to entry: PairedDevice, now: Date) throws -> DeviceEnvelope {
        let sent = UnixTime.seconds(now)
        return try MessageCodec.seal(kind: .upgradeAcknowledgement, payload: receipt, identity: identity, to: entry.card,
                                     scope: entry.pairingID.rawValue, preSharedKey: nil, sentAt: sent, expiresAt: sent + 600).envelope
    }

    private func sendUpgrade(_ entry: PairedDevice, owner: DeviceCard, epoch: UInt64, retry: Bool = false) async throws {
        let now = clock.now()
        guard upgradeRetryTasks[entry.pairingID] == nil, upgradeRetry[entry.pairingID].map({ $0 > now }) != true else { return }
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
        } else if entry.owesAcknowledgement(on: platform), let receipt = entry.receipt {
            if let saved = entry.acknowledgement, saved.expiresAt > now {
                envelope = saved
            } else {
                envelope = try sealAcknowledgement(receipt, to: entry, now: now)
                expected.acknowledgementPending = true
                expected.acknowledgement = envelope
                try await persist(expected, after: entry, epoch: epoch)
            }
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
        let permit = try registerUpgradePermit(for: entry.deviceID, epoch: epoch)
        do {
            guard try await registry.list().device(entry.deviceID) == expected else { throw DeviceMessageRefusal.bindingMismatch }
        } catch {
            releaseUpgradePermit(permit, for: entry.deviceID)
            throw error
        }
        // Other timer calls can schedule saves while the registry read is suspended.
        if retry, upgradeRetryTasks.count >= PairedDeviceList.maximumCount {
            releaseUpgradePermit(permit, for: entry.deviceID)
            return
        }
        upgradeRetry[entry.pairingID] = now.addingTimeInterval(30)
        if retry {
            upgradeRetryTasks[entry.pairingID] = Task { [expected] in
                defer { upgradeRetryTasks[entry.pairingID] = nil }
                try? await submitUpgrade(envelope, expected: expected, epoch: epoch, permit: permit)
            }
        } else {
            try await submitUpgrade(envelope, expected: expected, epoch: epoch, permit: permit)
        }
    }

    private func submitUpgrade(_ envelope: DeviceEnvelope, expected: PairedDevice, epoch: UInt64, permit: DeviceSendPermit) async throws {
        defer { releaseUpgradePermit(permit, for: expected.deviceID) }
        do {
            try await transport.send(envelope, permit: permit)
            // An inbound reply or removal can supersede a save while CloudKit is answering.
            guard sendPermits[expected.deviceID] === permit else { return }
            if expected.acknowledgement != nil {
                var delivered = expected
                delivered.acknowledgementPending = false
                try await persist(delivered, after: expected, epoch: epoch)
            }
            upgradeRetry[expected.pairingID] = clock.now().addingTimeInterval(30)
        } catch DeviceTransportError.rateLimited(let wait) {
            upgradeRetry[expected.pairingID] = clock.now().addingTimeInterval(max(wait ?? 30, 30))
            throw DeviceTransportError.rateLimited(retryAfter: wait)
        }
    }
}
