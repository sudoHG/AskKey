@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

final class DeviceUpgradeTests: XCTestCase {
    func seed(_ other: SimulatedDevice, on device: SimulatedDevice, pair: PairingID, flagged: Bool) throws {
        let legacy = try DeviceCard(bytes: other.identity.legacyCardBytes(platform: other.platform, at: 1_800_000_000), legacy: true)
        var entry = PairedDevice(card: legacy, pairingID: pair, displayName: "Local name", pairedAt: device.clock.now())
        entry.isApprover = flagged
        try device.store.savePairedDeviceList(PairedDeviceList(devices: [entry]))
    }

    func testInterruptedCommitPreservesConsentsFlagsAndIdentity() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS)
        let phone = try h.makeDevice(.iOS)
        let pair = PairingID(rawValue: Data(repeating: 42, count: 16))!
        try seed(phone, on: mac, pair: pair, flagged: true)
        try seed(mac, on: phone, pair: pair, flagged: false)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        let answering = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        XCTAssertEqual(answering.phase, .answering)
        XCTAssertFalse(answering.activeApprover)
        phone.identity.approvalBehavior = .cancel
        do {
            try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
            XCTFail("cancelled consent advanced the transaction")
        } catch DeviceIdentityError.authenticationCancelled {}
        XCTAssertEqual(try phone.store.loadPairedDeviceList().device(mac.id), answering)
        phone.restart()
        phone.identity.approvalBehavior = .sign
        try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
        _ = try await mac.poll()
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .authorizing)
        mac.restart()
        try await mac.messenger.consentToUpgrade(peer: phone.id, pairingID: pair, reason: "Upgrade")
        let committing = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        XCTAssertEqual(committing.phase, .committing)
        XCTAssertFalse(committing.activeApprover)
        let commit = try XCTUnwrap(committing.transaction?.outbox)
        h.transport.dropping(.upgradeAcknowledgement)
        h.clock.advance(by: 31)
        _ = try await phone.poll()
        let activePhone = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        XCTAssertEqual(activePhone.phase, .active)
        XCTAssertFalse(activePhone.isApprover)
        XCTAssertEqual(activePhone.card, mac.card)
        phone.restart()
        mac.restart()
        h.transport.interceptor = nil
        _ = try await mac.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.last, commit)
        _ = try await phone.poll()
        _ = try await mac.poll()
        let activeMac = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        XCTAssertTrue(activeMac.activeApprover)
        XCTAssertEqual(activeMac.card, phone.card)
        XCTAssertEqual(activeMac.pairingID, pair)
        XCTAssertEqual(activeMac.displayName, "Local name")
        XCTAssertEqual(activeMac.receipt, activePhone.receipt)
        XCTAssertEqual(phone.identity.approvalReasons.count, 2)
        XCTAssertEqual(mac.identity.approvalReasons.count, 1)
    }

    func testEightCommittingPeersFitAndRoundTripWithProofs() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS)
        var entries: [PairedDevice] = []
        for index in 0..<8 {
            let phone = try harness.makeDevice(.iOS)
            let pair = PairingID(rawValue: Data(repeating: UInt8(index), count: 16))!
            try seed(phone, on: mac, pair: pair, flagged: index.isMultiple(of: 2))
            var entry = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
            let proof = try UpgradeProof(owner: mac.card, peer: entry, candidate: phone.card)
            let m = RandomBytes.make(32), p = RandomBytes.make(32)
            let t = proof.transcript(macNonce: m, phoneNonce: p)
            let ready = try await proof.base + m + p + t + phone.identity.signWithApprovalKey(
                UpgradeProof.statement(.iOS, transcript: t), reason: "Upgrade")
            let commit = try await proof.base + t + mac.identity.signWithApprovalKey(
                UpgradeProof.statement(.macOS, transcript: t), reason: "Upgrade")
            let sealed = try MessageCodec.seal(kind: .upgradeCommit, payload: commit, identity: mac.identity, to: phone.card,
                                               scope: pair.rawValue, preSharedKey: nil, sentAt: 1800000000, expiresAt: 1800000600)
            entry.phase = .committing
            entry.transaction = UpgradeTransaction(candidate: phone.card.bytes, offer: proof.offer(macNonce: m),
                                                   ready: ready, commit: commit, outbox: sealed.envelope)
            entries.append(entry)
        }
        let list = try PairedDeviceList(devices: entries)
        let bytes = try list.serialized(owner: mac.card)
        XCTAssertGreaterThan(bytes.count, 65536)
        XCTAssertLessThanOrEqual(bytes.count + 32, 1048576)
        XCTAssertEqual(try PairedDeviceList(serialized: bytes, owner: mac.card), list)
        XCTAssertFalse(list.devices.contains(where: \.activeApprover))
    }

    func testProofRequiresBothApprovalSignaturesAndTheSavedNonces() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = PairingID(rawValue: Data(repeating: 95, count: 16))!
        try seed(phone, on: mac, pair: pair, flagged: false)
        let peer = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
        let proof = try UpgradeProof(owner: mac.card, peer: peer, candidate: phone.card)
        let m = RandomBytes.make(32), p = RandomBytes.make(32)
        let t = proof.transcript(macNonce: m, phoneNonce: p)
        let receipt = proof.base + t
        let a = try await phone.identity.signWithApprovalKey(UpgradeProof.statement(.iOS, transcript: t), reason: "Upgrade")
        let b = try await mac.identity.signWithApprovalKey(UpgradeProof.statement(.macOS, transcript: t), reason: "Upgrade")
        let ready = proof.base + m + p + t + a
        let commit = receipt + b
        XCTAssertEqual(try proof.checkReady(ready, macNonce: m, phoneNonce: p), t)
        XCTAssertNoThrow(try proof.checkCommit(commit, receipt: receipt))
        for offset in [0, 64] {
            var damagedReady = ready, damagedCommit = commit
            damagedReady[ready.count - 3373 + offset] ^= 1
            damagedCommit[commit.count - 3373 + offset] ^= 1
            XCTAssertThrowsError(try proof.checkReady(damagedReady, macNonce: m))
            XCTAssertThrowsError(try proof.checkCommit(damagedCommit, receipt: receipt))
        }
        for offset in [0, 2, 18, 34, 50, 82, 114, 146, 178] {
            var changed = ready
            changed[offset] ^= 1
            XCTAssertThrowsError(try proof.checkReady(changed, macNonce: m, phoneNonce: p))
        }
        let wrongRole = try await phone.identity.signWithApprovalKey(UpgradeProof.statement(.macOS, transcript: t), reason: "Upgrade")
        let messageKeys = try phone.identity.signWithMessageKey(UpgradeProof.statement(.iOS, transcript: t))
        for invalid in [wrongRole, messageKeys, b] {
            XCTAssertThrowsError(try proof.checkReady(proof.base + m + p + t + invalid, macNonce: m))
        }
    }

    func testLostOfferRetriesIdenticallyAndResealsOnlyAfterExpiry() async throws {
        let h = DeviceHarness(), pair = PairingID(rawValue: Data(repeating: 11, count: 16))!
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        h.transport.dropping(.upgradeOffer)
        _ = try await mac.poll()
        let first = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id)?.transaction)
        let envelope = try XCTUnwrap(first.outbox)
        mac.restart()
        _ = try await mac.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.last, envelope)
        h.clock.advance(by: 601)
        h.transport.interceptor = nil
        _ = try await mac.poll()
        let retried = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id)?.transaction)
        XCTAssertEqual(retried.offer, first.offer)
        XCTAssertEqual(retried.candidate, first.candidate)
        XCTAssertNotEqual(retried.outbox?.recordName, envelope.recordName)
        _ = try await phone.poll()
        let accepted = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        XCTAssertEqual(accepted.phase, .answering)
        XCTAssertEqual(accepted.transaction?.offer, first.offer)
        XCTAssertTrue(mac.identity.approvalReasons.isEmpty)
        XCTAssertTrue(phone.identity.approvalReasons.isEmpty)
    }

    func testLegacyPhoneRetriesTheExactPublicationThroughRestartUntilExpiry() async throws {
        let h = DeviceHarness(), pair = PairingID(rawValue: Data(repeating: 3, count: 16))!
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seed(mac, on: phone, pair: pair, flagged: false)
        _ = try await phone.poll()
        let first = try XCTUnwrap(h.transport.sentEnvelopes.last)
        h.clock.advance(by: 29)
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.count, 1)
        h.clock.advance(by: 1)
        _ = try await phone.poll()
        phone.restart()
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes, [first, first, first])
        XCTAssertEqual(h.transport.records(in: mac.id), [first])
        h.clock.advance(by: 570)
        _ = try await phone.poll()
        XCTAssertNotEqual(h.transport.sentEnvelopes.last?.recordName, first.recordName)
    }

    func testSuspendedAndInvalidatedUpgradeRetainsRecordAndFailureBudget() async throws {
        let h = DeviceHarness(), pair = PairingID(rawValue: Data(repeating: 2, count: 16))!
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        let access = mac.messenger.upgradeAccess
        let switchAccount: @Sendable () -> Void = { access.setAvailable(false); access.setAvailable(true) }
        h.transport.onZoneFetch = switchAccount
        _ = try await mac.poll()
        await XCTAssertNilAsync(await mac.messenger.inboxToken)
        h.transport.onZoneFetch = nil
        _ = try await phone.poll()
        let publication = try XCTUnwrap(h.transport.records(in: mac.id).first)
        access.setAvailable(false)
        for _ in 0..<4 {
            let report = try await mac.poll()
            XCTAssertTrue(report.outcomes.isEmpty, "a disabled poll fetches nothing")
            XCTAssertTrue(report.refusals.isEmpty)
        }
        access.setAvailable(true)
        h.transport.onZoneFetch = switchAccount
        h.transport.onNamedFetch = switchAccount
        for _ in 0..<2 {
            let zone = try await mac.poll()
            let named = try await mac.messenger.fetchNamedMessages([publication.recordName])
            XCTAssertEqual(zone.outcomes[publication.recordName], .failed)
            XCTAssertEqual(named.outcomes[publication.recordName], .failed)
            XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .legacy)
            let token = await mac.messenger.inboxToken
            XCTAssertNil(token)
            XCTAssertEqual(h.transport.records(in: mac.id), [publication])
        }
        h.transport.onNamedFetch = nil
        h.transport.onZoneFetch = nil
        mac.identity.beforePublicationKey = { access.setAvailable(false); access.setAvailable(true) }
        let invalidated = try await mac.poll()
        XCTAssertEqual(invalidated.outcomes[publication.recordName], .failed)
        let token = await mac.messenger.inboxToken
        XCTAssertNil(token)
        XCTAssertEqual(h.transport.records(in: mac.id), [publication])
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .legacy)
        mac.identity.beforePublicationKey = nil
        let recovered = try await mac.poll()
        XCTAssertEqual(recovered.outcomes[publication.recordName], .processed)
    }

    func testWrongPublicationSizeIsRefusedBeforeKeyAgreement() async throws {
        let h = DeviceHarness(), pair = PairingID(rawValue: Data(repeating: 6, count: 16))!
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        let original = try XCTUnwrap(h.transport.records(in: mac.id).first)
        mac.identity.beforePublicationKey = { XCTFail("invalid routing reached key agreement") }
        for size in [8598, 8600] {
            var malformed = original
            malformed.body = Data([2]) + Data(count: size - 1)
            h.transport.insert(malformed, intoInboxOf: mac.id)
            let report = try await mac.poll()
            XCTAssertEqual(report.refusals, [.malformed])
        }
    }

    func testLastActivePhoneRetriesAcknowledgementAfterTheCloudDeadlineWithoutAnotherCommit() async throws {
        let h = DeviceHarness(), pair = PairingID(rawValue: Data(repeating: 7, count: 16))!
        let mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        try seed(mac, on: phone, pair: pair, flagged: true)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
        h.clock.advance(by: 30)
        _ = try await phone.poll()
        _ = try await mac.poll()
        try await mac.messenger.consentToUpgrade(peer: phone.id, pairingID: pair, reason: "Upgrade")
        h.clock.advance(by: 30)
        _ = try await mac.poll()
        _ = try await phone.poll()
        XCTAssertEqual(try phone.store.loadPairedDeviceList().device(mac.id)?.phase, .active)
        XCTAssertTrue(h.transport.records(in: phone.id).isEmpty)
        let stored = try phone.store.loadPairedDeviceList()
        XCTAssertTrue(stored.needsUpgradePoll(on: .iOS))
        let original = try XCTUnwrap(stored.device(mac.id)?.acknowledgement)
        phone.restart()
        h.clock.advance(by: 30)
        h.transport.beforeSubmission = { [clock = h.clock] _ in clock.advance(by: 40) }
        h.transport.failNextSends(with: [.rateLimited(retryAfter: 80)])
        _ = try await phone.poll()
        h.transport.beforeSubmission = nil
        let attempts = h.transport.sentEnvelopes.count
        XCTAssertEqual(h.transport.sentEnvelopes.last, original)
        h.clock.advance(by: 79)
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.count, attempts)
        h.clock.advance(by: 1)
        _ = try await phone.poll()
        XCTAssertEqual(h.transport.sentEnvelopes.count, attempts + 1)
        XCTAssertEqual(h.transport.sentEnvelopes.last?.kind, Int64(MessageKind.upgradeAcknowledgement.rawValue))
        XCTAssertEqual(h.transport.sentEnvelopes.last, original)
        XCTAssertFalse(try phone.store.loadPairedDeviceList().needsUpgradePoll(on: .iOS))

        // An active entry written before the phone had a durable outbox.
        var old = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
        old.acknowledgement = nil
        let priorList = try PairedDeviceList(devices: [old])
        try phone.store.savePairedDeviceList(priorList)
        phone.restart()
        h.clock.advance(by: 601)
        XCTAssertTrue(priorList.needsUpgradePoll(on: .iOS))
        _ = try await phone.poll()
        let renewed = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id)?.acknowledgement)
        XCTAssertNotEqual(renewed.recordName, original.recordName)
        XCTAssertEqual(h.transport.sentEnvelopes.last, renewed)
        _ = try await mac.poll()
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .active)
    }

    func testRemovalOrReplacementDuringCommitWins() async throws {
        enum Change { case removeOnMac, replaceOnMac, removeOnPhone, removeBeforePhoneSeesCommit }
        for change in [Change.removeOnMac, .replaceOnMac, .removeOnPhone, .removeBeforePhoneSeesCommit] {
            let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
            let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 12, count: 16)))
            try seed(mac, on: phone, pair: pair, flagged: true)
            try seed(phone, on: mac, pair: pair, flagged: true)
            _ = try await phone.poll()
            _ = try await mac.poll()
            _ = try await phone.poll()
            try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
            h.clock.advance(by: 31)
            _ = try await phone.poll()
            _ = try await mac.poll()
            try await mac.messenger.consentToUpgrade(peer: phone.id, pairingID: pair, reason: "Upgrade")
            h.clock.advance(by: 31)
            _ = try await mac.poll()
            if change == .removeBeforePhoneSeesCommit {
                let ready = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
                XCTAssertEqual(ready.phase, .ready)
                XCTAssertFalse(ready.activeApprover)
                let now = UnixTime.seconds(h.clock.now())
                let wrongPair = try MessageCodec.seal(kind: .unpairNotice, payload: Data(repeating: 0, count: 16),
                                                      identity: mac.identity, to: phone.card, scope: pair.rawValue,
                                                      preSharedKey: nil, sentAt: now, expiresAt: now + 600)
                try await h.transport.send(wrongPair.envelope)
                let refused = try await phone.messenger.fetchNamedMessages([wrongPair.envelope.recordName])
                XCTAssertEqual(refused.outcomes[wrongPair.envelope.recordName], .refused(.bindingMismatch))
                XCTAssertEqual(try phone.store.loadPairedDeviceList().device(mac.id), ready)
                for kind in [MessageKind.deliveryCheck, .approvalRequest] {
                    let sealed = try await mac.messenger.seal(kind, pair.rawValue, to: phone.card,
                                                             lifetime: 600, now: h.clock.now())
                    try await h.transport.send(sealed.envelope)
                    let named = try await phone.messenger.fetchNamedMessages([sealed.envelope.recordName])
                    XCTAssertEqual(named.outcomes[sealed.envelope.recordName], .refused(.unknownSender))
                }
                let commit = try XCTUnwrap(h.transport.lastSent(.upgradeCommit, from: mac.id))
                let sent = try await mac.messenger.removeDevice(phone.id)
                XCTAssertTrue(sent)
                let notice = try XCTUnwrap(h.transport.lastSent(.unpairNotice, from: mac.id))
                let batch = try await phone.poll()
                XCTAssertEqual(batch.outcomes[notice.recordName], .failed)
                XCTAssertEqual(batch.outcomes[commit.recordName], .failed)
                let retry = try await phone.poll()
                XCTAssertEqual(retry.outcomes[commit.recordName], .refused(.unknownSender))
                XCTAssertNil(try phone.store.loadPairedDeviceList().device(mac.id))
                XCTAssertNil(h.transport.lastSent(.upgradeAcknowledgement, from: phone.id))
                continue
            }
            _ = try await phone.poll()
            let ack = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id)?.acknowledgement)
            XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .committing)
            if change != .removeOnPhone {
                let gate = Gate()
                defer { gate.open() }
                h.transport.beforeSubmission = { envelope in
                    if envelope.kind == Int64(MessageKind.upgradeCommit.rawValue) { await gate.wait() }
                }
                h.clock.advance(by: 31)
                let before = h.transport.sentEnvelopes.filter { $0.kind == 18 }
                let retry = Task { try await mac.poll() }
                try await gate.waitForArrivals(1)
                if change == .replaceOnMac {
                    let newID = try XCTUnwrap(PairingID(rawValue: Data(repeating: 19, count: 16)))
                    let replacement = PairedDevice(card: phone.card, pairingID: newID, displayName: "New", pairedAt: h.clock.now())
                    try await mac.messenger.commit(.add(replacement), permit: mac.messenger.upgradeAccess.permit())
                } else {
                    let sent = try await mac.messenger.removeDevice(phone.id)
                    XCTAssertTrue(sent)
                }
                gate.open()
                _ = try await retry.value
                XCTAssertEqual(before, h.transport.sentEnvelopes.filter { $0.kind == 18 })
                if change == .replaceOnMac {
                    let replaced = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
                    XCTAssertNotEqual(replaced.pairingID, pair)
                    continue
                }
                _ = try await phone.poll()
            } else {
                try await phone.messenger.sendDeliveryCheck(to: mac.id)
                await XCTAssertEqualAsync(try await mac.poll().refusals, [.unknownSender])
                h.transport.insert(ack, intoInboxOf: mac.id)
                let sent = try await phone.messenger.removeDevice(mac.id)
                XCTAssertTrue(sent)
                let removing = try await mac.poll()
                XCTAssertEqual(removing.outcomes[ack.recordName], .failed)
                let retry = try await mac.poll()
                XCTAssertEqual(retry.outcomes[ack.recordName], .refused(.unknownSender))
                h.transport.insert(ack, intoInboxOf: mac.id)
                await XCTAssertEqualAsync(try await mac.poll().refusals, [.unknownSender])
            }
            XCTAssertTrue(try mac.store.loadPairedDeviceList().devices.isEmpty)
            XCTAssertTrue(try phone.store.loadPairedDeviceList().devices.isEmpty)
        }
    }

    func testPublicationWithUnavailableIdentityReachesPollCaller() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 3, count: 16)))
        try seed(mac, on: phone, pair: pair, flagged: false)
        phone.identity.isUnusable = true
        do {
            _ = try await phone.poll()
            XCTFail("unusable publication key did not reach the caller")
        } catch DeviceIdentityError.unusable {}
        XCTAssertTrue(h.transport.sentEnvelopes.isEmpty)
    }

    func testPendingCandidateReservesItsPQKeysForPairingAndUpgrade() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), first = try h.makeDevice(.iOS)
        let seedBytes = try XCTUnwrap(first.identity.storedBlobs(platform: .iOS).hybrid?.recipient)
        let other = try h.makeDevice(.iOS, identity: SoftwareDeviceIdentity(messageKey: .init(), agreementKey: .init(),
                                                                            approvalKey: .init(), recipientSeed: seedBytes))
        let a = try XCTUnwrap(PairingID(rawValue: Data(repeating: 1, count: 16)))
        let b = try XCTUnwrap(PairingID(rawValue: Data(repeating: 2, count: 16)))
        try seed(mac, on: first, pair: a, flagged: true)
        try seed(first, on: mac, pair: a, flagged: true)
        _ = try await first.poll()
        _ = try await mac.poll()
        var list = try mac.store.loadPairedDeviceList()
        XCTAssertEqual(list.device(first.id)?.phase, .offered)
        let active = PairedDevice(card: other.card, pairingID: b, displayName: "Other", pairedAt: h.clock.now())
        XCTAssertThrowsError(try list.apply(.add(active))) { XCTAssertEqual($0 as? PairedDeviceListError, .keyConflict) }
        try seed(other, on: mac, pair: b, flagged: true)
        let legacy = try XCTUnwrap(mac.store.loadPairedDeviceList().device(other.id))
        try list.apply(.add(legacy))
        try mac.store.savePairedDeviceList(list)
        try seed(mac, on: other, pair: b, flagged: true)
        _ = try await other.poll()
        await XCTAssertEqualAsync(try await mac.poll().refusals, [.keyConflict])
        XCTAssertEqual(try mac.store.loadPairedDeviceList(), list)
    }

    func testSamePlatformLegacyPeerRemainsRemovableWithoutTraffic() async throws {
        let h = DeviceHarness()
        let phone = try h.makeDevice(.iOS), oldPhone = try h.makeDevice(.iOS)
        let pair = PairingID(rawValue: Data(repeating: 9, count: 16))!
        try seed(oldPhone, on: phone, pair: pair, flagged: false)
        phone.restart()
        _ = try await phone.poll()
        let entry = try XCTUnwrap(phone.store.loadPairedDeviceList().device(oldPhone.id))
        XCTAssertEqual(entry.phase, .legacy)
        XCTAssertFalse(try phone.store.loadPairedDeviceList().needsUpgradePoll(on: .iOS))
        XCTAssertTrue(try phone.store.loadPairedDeviceList().needsUpgradePoll(on: .macOS))
        XCTAssertFalse(entry.activeApprover)
        _ = try await phone.messenger.removeDevice(oldPhone.id)
        XCTAssertTrue(try phone.store.loadPairedDeviceList().devices.isEmpty)
        XCTAssertTrue(h.transport.sentEnvelopes.isEmpty)
    }

    func testRestartAtEveryUpgradeWriteAndLostPacket() async throws {
        // Walk every journal write on each platform, then drop the first instance of every wire kind.
        for platform in [DevicePlatform.macOS, .iOS] {
            var boundary = 1
            while true {
                let reached = try await runInterruptedUpgrade(at: boundary, on: platform, dropping: nil)
                if !reached { break }
                boundary += 1
                XCTAssertLessThan(boundary, 15)
                if boundary >= 15 { break }
            }
            XCTAssertGreaterThanOrEqual(boundary, 5)
        }
        for kind in 15...19 {
            let reached = try await runInterruptedUpgrade(at: nil, on: .macOS, dropping: Int64(kind))
            XCTAssertTrue(reached, "kind \\(kind)")
        }
    }

    private func runInterruptedUpgrade(at boundary: Int?, on platform: DevicePlatform, dropping kind: Int64?) async throws -> Bool {
        let harness = DeviceHarness()
        let storage = InMemoryPairedDeviceListStore()
        let interruption = InterruptedUpgradeStore(storage: storage, boundary: boundary)
        let instrumented = try SimulatedDevice(identity: SoftwareDeviceIdentity(), store: storage, platform: platform,
                                           harness: harness, registryStore: interruption)
        let mac = platform == .macOS ? instrumented : try harness.makeDevice(.macOS)
        let phone = platform == .iOS ? instrumented : try harness.makeDevice(.iOS)
        let pair = PairingID(rawValue: Data(repeating: 52, count: 16))!
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        if let kind {
            harness.transport.interceptor = { message in
                if message.kind == kind, interruption.cut() { return .drop }
                return .deliver
            }
        }
        var restarted = false
        for _ in 0..<24 {
            for (device, peer) in [(phone, mac), (mac, phone)] {
                _ = try await device.poll()
                if interruption.triggered && !restarted { break }
                let entry = try XCTUnwrap(device.store.loadPairedDeviceList().device(peer.id))
                if entry.phase == .authorizing || entry.phase == .answering {
                    do { try await device.messenger.consentToUpgrade(peer: peer.id, pairingID: pair, reason: "Upgrade") }
                    catch InterruptedUpgradeStore.Failure.powerLoss {}
                }
                if interruption.triggered && !restarted { break }
            }
            if interruption.triggered && !restarted {
                phone.restart()
                mac.restart()
                restarted = true
            }
            let m = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
            let p = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
            if m.phase == .active && p.phase == .active {
                XCTAssertTrue(m.activeApprover)
                XCTAssertFalse(p.activeApprover)
                XCTAssertEqual(m.receipt, p.receipt)
                XCTAssertEqual(m.card, phone.card)
                XCTAssertEqual(p.card, mac.card)
                XCTAssertEqual(m.pairingID, pair)
                return restarted
            }
            XCTAssertFalse(m.activeApprover)
            harness.clock.advance(by: 31)
        }
        XCTFail("the interrupted upgrade did not finish")
        return restarted
    }

    func testRemovalOrNewPairDuringUpgradeConsentWins() async throws {
        for replace in [false, true] {
            let h = DeviceHarness()
            let phone = try h.makeDevice(.iOS), mac = try h.makeDevice(.macOS)
            let pair = PairingID(rawValue: Data(repeating: 32, count: 16))!
            try seed(phone, on: mac, pair: pair, flagged: true)
            try seed(mac, on: phone, pair: pair, flagged: true)
            _ = try await phone.poll()
            _ = try await mac.poll()
            _ = try await phone.poll()
            let newPair = PairingID(rawValue: Data(repeating: 9, count: 16))!
            let newEntry = PairedDevice(card: mac.card, pairingID: newPair, displayName: "New pair", pairedAt: h.clock.now())
            let after = try PairedDeviceList(devices: replace ? [newEntry] : [])
            let store = phone.store
            phone.identity.duringApprovalPrompt = { try? store.savePairedDeviceList(after) }
            do {
                try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
                XCTFail("stale consent changed the new list")
            } catch DeviceMessageRefusal.bindingMismatch {}
            XCTAssertEqual(try store.loadPairedDeviceList().devices, after.devices)
            XCTAssertFalse(h.transport.sentEnvelopes.contains { $0.kind == 17 })
        }
    }

    func testRevocationDuringConsentCannotWriteReady() async throws {
        let h = DeviceHarness()
        let mac = try h.makeDevice(.macOS)
        let phone = try h.makeDevice(.iOS)
        let pair = PairingID(rawValue: Data(repeating: 17, count: 16))!
        try seed(phone, on: mac, pair: pair, flagged: true)
        try seed(mac, on: phone, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        let before = phone.store.storedBytes
        let access = phone.messenger.upgradeAccess
        phone.identity.duringApprovalPrompt = { access.setAvailable(false); access.setAvailable(true) }
        do {
            try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
            XCTFail("stale consent committed")
        } catch DeviceMessageRefusal.bindingMismatch {}
        XCTAssertEqual(phone.store.storedBytes, before)
        XCTAssertFalse(h.transport.sentEnvelopes.contains { $0.kind == 17 })
    }
}

private final class InterruptedUpgradeStore: PairedDeviceListStore, @unchecked Sendable {
    enum Failure: Error { case powerLoss }
    let storage: InMemoryPairedDeviceListStore
    let boundary: Int?
    private let lock = NSLock()
    private var writes = 0
    private var stopped = false
    var triggered: Bool { lock.withLock { stopped } }

    init(storage: InMemoryPairedDeviceListStore, boundary: Int?) {
        self.storage = storage
        self.boundary = boundary
    }

    func cut() -> Bool {
        lock.withLock {
            if stopped { return false }
            stopped = true
            return true
        }
    }

    func loadPairedDeviceList() throws -> PairedDeviceList { try storage.loadPairedDeviceList() }

    func savePairedDeviceList(_ list: PairedDeviceList) throws {
        let interrupt = lock.withLock {
            writes += 1
            return writes == boundary
        }
        if interrupt, cut() { throw Failure.powerLoss }
        try storage.savePairedDeviceList(list)
    }
}
