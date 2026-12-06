import CryptoKit
import Foundation

/// Only the protocol can create this capability. The store checks the predecessor under its writer lock.
public struct VerifiedUpgradeChange: Sendable {
    fileprivate let previous: PairedDevice
    fileprivate let next: PairedDevice
    fileprivate let permit: DeviceSendPermit
    /// Clears a saved acknowledgement's pending flag on the entry as stored, which may carry newer local
    /// fields (a delivery check, a name), as long as its protocol state is still `previous`'s.
    fileprivate var settlesAcknowledgement = false

    public func commit(to current: PairedDeviceList, save: (PairedDeviceList) throws -> Void) throws {
        try DeviceSendPermit.submit(with: permit) {
            guard let stored = current.device(previous.deviceID), stored.pairingID == previous.pairingID,
                  settlesAcknowledgement ? stored.sameProtocolState(as: previous) : stored == previous,
                  current.devices.filter({ $0.pairingID == previous.pairingID }).count == 1 else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            var target = next
            if settlesAcknowledgement {
                target = stored
                target.acknowledgementPending = false
            }
            var updated = current
            do { try updated.apply(.add(target)) }
            catch PairedDeviceListError.keyConflict { throw DeviceMessageRefusal.keyConflict }
            try save(updated)
        }
    }
}

extension DeviceMessenger {
    private func persist(_ next: PairedDevice, after previous: PairedDevice, epoch: UInt64) async throws {
        guard let owner = identity.frozenCard else { throw DeviceIdentityError.unusable }
        _ = try next.validate(owner: owner)
        let permit = try registerUpgradePermit(for: next, epoch: epoch)
        defer { releaseUpgradePermit(permit, for: next.deviceID) }
        try await registry.apply(VerifiedUpgradeChange(previous: previous, next: next, permit: permit))
    }

    private func registerUpgradePermit(for entry: PairedDevice, epoch: UInt64) throws -> DeviceSendPermit {
        let peer = entry.deviceID
        guard changingPeers[peer] == nil, !upgradeAccess.isRevoked(entry.pairingID) else {
            throw DeviceMessageRefusal.bindingMismatch
        }
        let permit = DeviceSendPermit(access: upgradeAccess, epoch: epoch, pairing: entry.pairingID)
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
            try await sendUpgrade(next, owner: owner, epoch: epoch, advanced: next.phase != entry.phase)
            return .processed
        }

        guard (platform == .macOS ? [.upgradeReady, .upgradeAcknowledgement] : [.upgradeOffer, .upgradeCommit]).contains(kind)
        else { throw DeviceMessageRefusal.unexpectedKind }
        let inner = try MessageCodec.open(envelope, routing: routing, ownID: deviceID, identity: identity,
                                          scope: entry.pairingID.rawValue, preSharedKey: nil, now: now)
        let candidate: DeviceCard
        if kind == .upgradeOffer {
            guard [.legacy, .ready].contains(entry.phase), inner.payload.count == 8748 else { throw DeviceMessageRefusal.bindingMismatch }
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
            let m = try proof.checkOffer(payload)
            if let tx = entry.transaction {
                guard tx.offer == payload, tx.candidate == candidate.bytes else { throw DeviceMessageRefusal.bindingMismatch }
            } else {
                // The phone answers at once; the old pins and the new message keys authorize it.
                let p = RandomBytes.make(32)
                next.phase = .ready
                next.legacyPublication = nil
                next.transaction = UpgradeTransaction(candidate: candidate.bytes, offer: payload, phoneNonce: p,
                                                      ready: proof.ready(macNonce: m, phoneNonce: p))
            }
        case .upgradeReady:
            guard [.offered, .committing].contains(entry.phase), var tx = entry.transaction else {
                throw DeviceMessageRefusal.bindingMismatch
            }
            let t = try proof.checkReady(payload, macNonce: proof.checkOffer(tx.offer))
            if let ready = tx.ready {
                guard ready == payload else { throw DeviceMessageRefusal.bindingMismatch }
            } else {
                tx.ready = payload
                tx.commit = proof.base + t
                tx.outbox = nil
                next.transaction = tx
                next.phase = .committing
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
        try await sendUpgrade(next, owner: owner, epoch: epoch, advanced: next.phase != entry.phase)
        return .processed
    }

    func retryUpgrades() async throws {
        guard let owner = identity.frozenCard, let epoch = try? upgradeAccess.token(), let list = try? await registry.list() else { return }
        // A step queued for a pairing that was removed, or that owes nothing more, cannot keep settling waiting.
        let owing = list.devices.filter { $0.platform != platform && ($0.phase != .active || $0.owesAcknowledgement(on: platform)) }
        queuedAdvances.formIntersection(owing.map(\.pairingID))

        for entry in list.devices where entry.platform != platform {
            guard entry.phase != .active || entry.owesAcknowledgement(on: platform) else { continue }
            guard upgradeRetryTasks[entry.pairingID] == nil,
                  list.devices.filter({ $0.pairingID == entry.pairingID }).count == 1,
                  upgradeInFlight.insert(entry.pairingID).inserted else { continue }
            defer { upgradeInFlight.remove(entry.pairingID) }
            do { try await sendUpgrade(entry, owner: owner, epoch: epoch, advanced: queuedAdvances.contains(entry.pairingID)) }
            catch let error as DeviceIdentityError where error == .unusable || error == .secureEnclaveUnavailable { throw error }
            catch { continue }
        }
    }

    private func sealAcknowledgement(_ receipt: Data, to entry: PairedDevice, now: Date) throws -> DeviceEnvelope {
        let sent = UnixTime.seconds(now)
        return try MessageCodec.seal(kind: .upgradeAcknowledgement, payload: receipt, identity: identity, to: entry.card,
                                     scope: entry.pairingID.rawValue, preSharedKey: nil, sentAt: sent, expiresAt: sent + 600).envelope
    }

    /// Submits the entry's current step in the background. A step that `advanced` the phase goes out at
    /// once, or right after a save of the earlier step that is still out; resends of the same step wait
    /// 30 seconds per peer, and every send honors CloudKit's retry-after.
    private func sendUpgrade(_ entry: PairedDevice, owner: DeviceCard, epoch: UInt64, advanced: Bool = false) async throws {
        // From preparation until the save is handed off, settling waits for this send.
        beginUpgradeActivity()
        defer { endUpgradeActivity() }
        let now = clock.now()
        if upgradeRetryTasks[entry.pairingID] != nil {
            if advanced { queuedAdvances.insert(entry.pairingID) }
            return
        }
        guard upgradeBackoff[entry.pairingID].map({ $0 > now }) != true,
              advanced || upgradeRetry[entry.pairingID].map({ $0 > now }) != true else { return }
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
        let permit = try registerUpgradePermit(for: entry, epoch: epoch)
        do {
            guard try await registry.list().device(entry.deviceID) == expected else { throw DeviceMessageRefusal.bindingMismatch }
        } catch {
            releaseUpgradePermit(permit, for: entry.deviceID)
            throw error
        }
        // Other timer calls can schedule saves while the registry read is suspended.
        guard upgradeRetryTasks[entry.pairingID] == nil, upgradeRetryTasks.count < PairedDeviceList.maximumCount else {
            releaseUpgradePermit(permit, for: entry.deviceID)
            if advanced { queuedAdvances.insert(entry.pairingID) }
            return
        }
        queuedAdvances.remove(entry.pairingID)
        upgradeRetry[entry.pairingID] = now.addingTimeInterval(30)
        beginUpgradeActivity()
        upgradeRetryTasks[entry.pairingID] = Task { [expected] in
            try? await submitUpgrade(envelope, expected: expected, epoch: epoch, permit: permit)
            upgradeRetryTasks[entry.pairingID] = nil
            await sendQueuedAdvances()
            endUpgradeActivity()
        }
    }

    /// The first step of each phase that advanced behind a save, once that save is over. It re-reads
    /// the pairing, takes a fresh permit for the current gate and keeps CloudKit's retry-after.
    private func sendQueuedAdvances() async {
        guard let owner = identity.frozenCard else { return }
        for pairingID in Array(queuedAdvances) {
            // Claim the step before any suspension, so a concurrent retry cannot send it a second time.
            guard queuedAdvances.contains(pairingID), upgradeRetryTasks[pairingID] == nil,
                  upgradeInFlight.insert(pairingID).inserted else { continue }
            defer { upgradeInFlight.remove(pairingID) }
            queuedAdvances.remove(pairingID)
            guard let epoch = try? upgradeAccess.token(), let list = try? await registry.list() else {
                queuedAdvances.insert(pairingID)
                return
            }
            let entries = list.devices.filter { $0.pairingID == pairingID }
            guard let entry = entries.first, entries.count == 1, entry.platform != platform else { continue }
            try? await sendUpgrade(entry, owner: owner, epoch: epoch, advanced: true)
        }
    }

    /// How many upgrade steps CloudKit created as new records since this messenger started; a resend
    /// that found its record already saved does not count. A background push compares it before and
    /// after its handling to tell whether the wake created anything.
    public var savedUpgradeSends: UInt64 { upgradeSaves }

    /// Waits until no upgrade send is being prepared or saved, including each step queued behind a save
    /// and a step a concurrent retry claimed, or until `deadline` on this messenger's clock. A background
    /// push calls it before the system may suspend the app. Returns whether nothing was left; on false,
    /// the durable step is retried at the next wake.
    public func settleUpgradeSends(until deadline: Date) async -> Bool {
        guard upgradeActivity > 0 else { return queuedAdvances.isEmpty }
        guard clock.now() < deadline else { return false }
        let id = UUID(), clock = self.clock
        var timer: Task<Void, Never>?
        let idle = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            upgradeIdleWaiters[id] = continuation
            timer = Task {
                do { try await clock.sleep(until: deadline) } catch { return }
                upgradeIdleWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
        timer?.cancel()
        return idle && queuedAdvances.isEmpty
    }

    private func beginUpgradeActivity() { upgradeActivity += 1 }

    private func endUpgradeActivity() {
        upgradeActivity -= 1
        guard upgradeActivity == 0 else { return }
        let waiters = upgradeIdleWaiters.values
        upgradeIdleWaiters = [:]
        for waiter in waiters { waiter.resume(returning: true) }
    }

    private func submitUpgrade(_ envelope: DeviceEnvelope, expected: PairedDevice, epoch: UInt64, permit: DeviceSendPermit) async throws {
        defer { releaseUpgradePermit(permit, for: expected.deviceID) }
        do {
            if try await transport.sendCreatingRecord(envelope, permit: permit) { upgradeSaves &+= 1 }
            // An inbound reply or removal can supersede a save while CloudKit is answering.
            guard permit.isValid, sendPermits[expected.deviceID] === permit else { return }
            // A delivery check or a rename may change the entry's other fields while CloudKit answers; the
            // saved acknowledgement still settles in one write, or it would be sent again every 30 seconds.
            if expected.acknowledgement != nil {
                let permit = try registerUpgradePermit(for: expected, epoch: epoch)
                defer { releaseUpgradePermit(permit, for: expected.deviceID) }
                var delivered = expected
                delivered.acknowledgementPending = false
                try await registry.apply(VerifiedUpgradeChange(previous: expected, next: delivered, permit: permit,
                                                               settlesAcknowledgement: true))
            }
            upgradeRetry[expected.pairingID] = clock.now().addingTimeInterval(30)
        } catch DeviceTransportError.rateLimited(let wait) {
            upgradeBackoff[expected.pairingID] = clock.now().addingTimeInterval(max(wait ?? 30, 30))
            throw DeviceTransportError.rateLimited(retryAfter: wait)
        }
    }
}
