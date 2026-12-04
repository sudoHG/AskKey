@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// The approval flag, list serialization version 2 (ADR 0014 → Approvers)
/// and the removal hook (ADR 0014 → Revocation; #310 acceptance 6).
final class ApprovalFlagTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ identity: SoftwareDeviceIdentity = SoftwareDeviceIdentity(), pairing: UInt8 = 1,
                       name: String = "Phone") throws -> PairedDevice {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        return PairedDevice(card: try DeviceCard.make(identity: identity, platform: .iOS, createdAt: now),
                     pairingID: PairingID(rawValue: Data(repeating: pairing, count: 16))!, displayName: name, pairedAt: now)
    }

    func testTheFlagStartsOffAndNoListChangeTurnsItOn() throws {
        let device = try entry()
        XCTAssertFalse(device.isApprover, "the initializer leaves the flag off")
        let id = device.deviceID
        var list = try PairedDeviceList(devices: [device])
        let changes: [PairedDeviceChange] = [
            .rename(id, pairingID: device.pairingID, displayName: "Renamed"),
            .recordReached(id, pairingID: device.pairingID, at: now.addingTimeInterval(5)),
            .recordDeliveryCheck(id, pairingID: device.pairingID, messageID: .random(), result: .replied(at: now.addingTimeInterval(7))),
            .add(device),
        ]
        for change in changes {
            try list.apply(change)
            XCTAssertFalse(try XCTUnwrap(list.device(id)).isApprover, "\(change) leaves the flag off")
        }
    }

    func testEveryListChangeKeepsTheFlagAndAnAddStoresTheFlagItCarries() throws {
        let identity = SoftwareDeviceIdentity()
        let device = try entry(identity)
        let id = device.deviceID
        var flagged = device
        flagged.isApprover = true
        var list = try PairedDeviceList(devices: [flagged, try entry(pairing: 2, name: "Other")])
        let check = MessageID.random()
        let changes: [PairedDeviceChange] = [
            .rename(id, pairingID: device.pairingID, displayName: "Renamed"),
            .recordReached(id, pairingID: device.pairingID, at: now.addingTimeInterval(5)),
            .recordDeliveryCheck(id, pairingID: device.pairingID, messageID: check, result: .pending(sentAt: now.addingTimeInterval(6))),
            .recordDeliveryCheck(id, pairingID: device.pairingID, messageID: check, result: .noReply(sentAt: now.addingTimeInterval(6))),
            .recordDeliveryCheck(id, pairingID: device.pairingID, messageID: check, result: .replied(at: now.addingTimeInterval(7))),
            .add(flagged),
            .remove(list.devices[1].deviceID, pairingID: list.devices[1].pairingID),
        ]
        for change in changes {
            try list.apply(change)
            XCTAssertTrue(try XCTUnwrap(list.device(id)).isApprover, "\(change) keeps the flag")
        }
        try list.apply(.remove(id, pairingID: device.pairingID))
        try list.apply(.add(flagged))
        XCTAssertTrue(try XCTUnwrap(list.device(id)).isApprover, "an add stores the flag the pairing set (#336)")
        try list.apply(.add(try entry(identity, pairing: 3)))
        XCTAssertFalse(try XCTUnwrap(list.device(id)).isApprover, "an entry added without the flag replaces it as given")
        var again = try entry(identity, pairing: 4)
        again.isApprover = true
        try list.apply(.add(again))
        XCTAssertEqual(list.device(id)?.pairingID, again.pairingID)
        XCTAssertTrue(try XCTUnwrap(list.device(id)).isApprover, "pairing again stores the new entry's flag")
    }

    func testSerializationVersionThreeCarriesTheFlag() throws {
        var second = try entry(pairing: 2, name: "Two")
        second.isApprover = true
        let list = try PairedDeviceList(devices: [try entry(name: "One"), second])
        let owner = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: now)
        let data = try list.serialized(owner: owner)
        let decoded = try PairedDeviceList(serialized: data, owner: owner)
        XCTAssertEqual(decoded, list)
        XCTAssertEqual(decoded.devices.map(\.isApprover), [false, true])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 3)
        let entries = try XCTUnwrap(json["devices"] as? [[String: Any]])
        XCTAssertEqual(entries.map { $0["approver"] as? Bool }, [false, true])
        XCTAssertEqual(PairedDeviceList.serializationVersion, 3)
    }

    func testVersionOneDecodesWithEveryFlagOffAndVersionTwoRequiresIt() throws {
        var first = try entry(name: "One")
        first.isApprover = true
        let list = try PairedDeviceList(devices: [first, try entry(pairing: 2, name: "Two")])
        let owner = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: now)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try list.serialized(owner: owner)) as? [String: Any])
        json["owner"] = nil
        var entries = try XCTUnwrap(json["devices"] as? [[String: Any]])

        for index in entries.indices {
            entries[index]["phase"] = nil
            entries[index]["card"] = try SoftwareDeviceIdentity().legacyCardBytes(platform: .iOS, at: 1_800_000_000).base64EncodedString()
        }
        json["version"] = 1
        json["devices"] = entries.map { var entry = $0; entry["approver"] = nil; return entry }
        let versionOne = try PairedDeviceList(serialized: try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(versionOne.devices.map(\.isApprover), [false, false])
        XCTAssertEqual(versionOne.devices.map(\.displayName), ["One", "Two"])
        XCTAssertEqual(try PairedDeviceList(serialized: try versionOne.serialized()).devices.count, 2, "rewritten as version 2")
        XCTAssertTrue(String(decoding: try versionOne.serialized(), as: UTF8.self).contains("\"version\":2"))

        json["devices"] = entries
        let flaggedVersionOne = try PairedDeviceList(serialized: try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(flaggedVersionOne.devices.map(\.isApprover), [false, false], "version 1 has no flags to read")

        json["version"] = 2
        entries[1]["approver"] = nil
        json["devices"] = entries
        XCTAssertThrowsError(try PairedDeviceList(serialized: try JSONSerialization.data(withJSONObject: json)),
                             "version 2 requires the key") { XCTAssertEqual($0 as? PairedDeviceListError, .malformed) }
        for wrong: Any in ["true", 1, NSNull()] {
            entries[1]["approver"] = wrong
            json["devices"] = entries
            XCTAssertThrowsError(try PairedDeviceList(serialized: try JSONSerialization.data(withJSONObject: json)),
                                 "approver \(wrong)") { XCTAssertEqual($0 as? PairedDeviceListError, .malformed) }
        }
    }

    // MARK: The removal hook

    func testExpiredConfirmationCannotRevokeThePairItWouldReplace() async throws {
        let peer = SoftwareDeviceIdentity()
        let old = try entry(peer), replacement = try entry(peer, pairing: 2)
        let list = try PairedDeviceList(devices: [old])
        let mac = try DeviceHarness().makeDevice(.macOS, list: list, removalHook: { _ in XCTFail("unexpected removal") })
        let access = mac.messenger.upgradeAccess
        access.observed(list)
        let confirmation = try access.permit()
        access.invalidateAccount()
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        await XCTAssertThrowsErrorAsync(try await mac.messenger.commit(.add(replacement), permit: confirmation))
        XCTAssertEqual(try mac.store.loadPairedDeviceList(), list)
        XCTAssertTrue(try access.permit(for: old.pairingID).isValid)
    }

    func testAccountInterruptionDuringReplacementCleanupPreservesCommittedPairing() async throws {
        let harness = DeviceHarness(), cleanup = Gate()
        let mac = try harness.makeDevice(.macOS, removalHook: { _ in await cleanup.wait() })
        let phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        let old = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        harness.clock.advance(by: 11 * 60)
        let replacement = Task { try await harness.pair(mac, phone) }
        try await cleanup.waitForArrivals(1)
        let new = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        let access = mac.messenger.upgradeAccess
        XCTAssertNotEqual(old.pairingID, new.pairingID)
        await XCTAssertNilAsync(await mac.pairingID(), "the sheet waits for cleanup after the pin commits")
        XCTAssertTrue(access.isRevoked(old.pairingID))
        access.invalidateAccount()
        await mac.messenger.abandonPairingForAccountChange()
        cleanup.open()
        _ = try await replacement.value
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        try await mac.messenger.advanceTimers()
        await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, new.pairingID)
        XCTAssertTrue(try access.permit(for: new.pairingID).isValid)
    }

    func testTheHookRunsBeforeARemovalOnThisDeviceCommits() async throws {
        let fixture = try await ApprovalFixture.make()
        let entry = try await fixture.macEntryForPhone()
        try await fixture.mac.messenger.removeDevice(fixture.phone.id)
        XCTAssertEqual(fixture.removals.entries.map(\.pairingID), [entry.pairingID])
        XCTAssertEqual(fixture.removals.entries.first?.isApprover, true, "the hook sees the entry as it was")
        XCTAssertTrue(fixture.removals.allBeforeCommit)
        await XCTAssertNilAsync(try await fixture.mac.entry(for: fixture.phone))
    }

    func testTheHookRunsBeforeTheRemovalAnUnpairNoticeCausesCommits() async throws {
        let fixture = try await ApprovalFixture.make()
        let entry = try await fixture.macEntryForPhone()
        try await fixture.phone.messenger.removeDevice(fixture.mac.id)
        XCTAssertTrue(fixture.removals.entries.isEmpty)
        let report = try await fixture.mac.poll()
        XCTAssertEqual(report.failed, 1, "revocation keeps the notice for another batch")
        XCTAssertEqual(fixture.removals.entries.map(\.deviceID), [entry.deviceID])
        XCTAssertEqual(fixture.removals.entries.map(\.pairingID), [entry.pairingID])
        XCTAssertTrue(fixture.removals.allBeforeCommit)
        await XCTAssertNilAsync(try await fixture.mac.entry(for: fixture.phone))
    }

    func testTheHookRunsAfterAtomicReplacementAndBeforeAnUndo() async throws {
        let fixture = try await ApprovalFixture.make()
        let (mac, phone, harness) = (fixture.mac!, fixture.phone!, fixture.harness)
        let old = try await fixture.macEntryForPhone()
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        let onlooker = try harness.makeDevice(.iOS)
        harness.transport.delaying(.pairingRequest, from: onlooker.id)
        try await onlooker.messenger.joinPairing(scannedText: qr.text, displayName: "Onlooker")
        harness.transport.interceptor = nil
        try await mac.poll()
        try await phone.poll()
        try await mac.poll()
        try await mac.confirm()
        try await phone.confirm()
        try await mac.poll()
        let new = try await fixture.macEntryForPhone()
        XCTAssertNotEqual(new.pairingID, old.pairingID)
        XCTAssertTrue(new.isApprover, "pairing again flags the new entry (#336)")
        XCTAssertEqual(fixture.removals.entries.map(\.pairingID), [old.pairingID], "the replaced entry was announced")
        XCTAssertEqual(fixture.removals.storedAtCall, [false])

        // A QR holder withdraws within the new session, which undoes its result.
        harness.transport.releaseDelayed()
        await onlooker.messenger.cancelPairing()
        try await mac.poll()
        XCTAssertEqual(fixture.removals.entries.map(\.pairingID), [old.pairingID, new.pairingID])
        XCTAssertEqual(fixture.removals.storedAtCall, [false, true])
        await XCTAssertNilAsync(try await mac.entry(for: phone))
    }

    func testClosingDuringReplacementCleanupPreservesThePinWithoutCancellingThePeer() async throws {
        let harness = DeviceHarness()
        let store = InMemoryPairedDeviceListStore()
        let log = RemovalLog()
        let record = log.hook(store: store)
        let canceller = Canceller()
        let mac = try SimulatedDevice(identity: SoftwareDeviceIdentity(), store: store, platform: .macOS, harness: harness,
                                  options: .init(removalHook: { entry in
                                      await record(entry)
                                      await canceller.cancel(onRemovalOf: entry)
                                  }))
        let phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        harness.clock.advance(by: 11 * 60)
        let old = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        canceller.arm(mac.messenger, cancellingOn: old.pairingID)

        // The user closes the sheet while cleanup is handling the superseded entry.
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        try await mac.poll()
        try await phone.poll()
        try await mac.poll()
        try await mac.confirm()
        try await phone.confirm()
        try await mac.poll()

        try await phone.poll()
        let new = try await XCTUnwrapAsync(await mac.pairingID())
        XCTAssertNotEqual(new, old.pairingID)
        XCTAssertEqual(log.entries.map(\.pairingID), [old.pairingID])
        XCTAssertEqual(log.storedAtCall, [false])
        await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, new)
        await XCTAssertEqualAsync(try await phone.entry(for: mac)?.pairingID, new)
        XCTAssertNil(harness.transport.lastSent(.pairingCancellation, from: mac.id))
    }

    func testFailedPeerUndoAfterSameAccountRecoveryIsRetriedUntilItCommits() async throws {
        let harness = DeviceHarness()
        let store = InMemoryPairedDeviceListStore()
        let failer = FailFirstRollback()
        let mac = try SimulatedDevice(identity: SoftwareDeviceIdentity(), store: store, platform: .macOS, harness: harness,
                                  options: .init(removalHook: { entry in
                                      if failer.shouldFail(entry) { store.failNextSaves(1) }
                                  }))
        let phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        harness.clock.advance(by: 11 * 60)
        let old = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        failer.arm(keeping: old.pairingID)

        // The phone cancels before it receives the Mac's confirmation.
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        try await mac.poll()
        try await phone.poll()
        try await mac.poll()
        harness.transport.delaying(.pairingConfirmation, from: mac.id)
        try await mac.confirm()
        try await phone.confirm()
        try await mac.poll()
        let new = try await XCTUnwrapAsync(try await mac.entry(for: phone))
        let access = mac.messenger.upgradeAccess
        access.invalidateAccount()
        await phone.messenger.cancelPairing()
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        try await mac.poll()
        await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, new.pairingID)
        XCTAssertTrue(access.isRevoked(new.pairingID))
        try await mac.poll()
        XCTAssertEqual(failer.rollbackAttempts, 2, "the failed rollback, then its retry")
        await XCTAssertNilAsync(try await mac.entry(for: phone), "the retried rollback removed the flagged entry")
    }

    func testTheRegistryAnnouncesEveryEntryAWriteRemovesEvenWhenTheListChangesDuringTheHook() async throws {
        let identity = SoftwareDeviceIdentity()
        let first = try entry(identity, pairing: 1)
        let second = try entry(identity, pairing: 2)
        let third = try entry(identity, pairing: 3)
        let store = InMemoryPairedDeviceListStore(try PairedDeviceList(devices: [first]))
        let registry = PairedDeviceRegistry(store: store)
        let log = RemovalLog()
        let record = log.hook(store: store)
        let interfered = Interference()
        let outcome = try await registry.apply(.add(third)) { entry in
            await record(entry)
            // Another writer pairs again while the first hook runs.
            if interfered.once() { _ = try? await registry.apply(.add(second)) }
        }
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(log.entries.map(\.pairingID), [first.pairingID, second.pairingID],
                       "the entry the write finally removed was announced too")
        XCTAssertTrue(log.allBeforeCommit)
        XCTAssertEqual(try store.loadPairedDeviceList().devices.map(\.pairingID), [third.pairingID])

        let dropped = try await registry.apply(.remove(identity.deviceID, pairingID: first.pairingID)) { _ in
            XCTFail("a dropped change removes nothing")
        }
        XCTAssertEqual(dropped, .dropped)
    }
}

private final class Interference: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func once() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

/// Cancels the Mac's pairing session from inside the removal hook, once.
private final class Canceller: @unchecked Sendable {
    private let lock = NSLock()
    private var messenger: DeviceMessenger?
    private var pairingID: PairingID?

    func arm(_ messenger: DeviceMessenger, cancellingOn pairingID: PairingID) {
        lock.withLock {
            self.messenger = messenger
            self.pairingID = pairingID
        }
    }

    func cancel(onRemovalOf entry: PairedDevice) async {
        let target = lock.withLock { () -> DeviceMessenger? in
            guard entry.pairingID == pairingID else { return nil }
            pairingID = nil
            return messenger
        }
        await target?.cancelPairing()
    }
}

/// Makes the first removal of an entry other than `kept` fail its write.
private final class FailFirstRollback: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: PairingID?
    private var attempts = 0

    var rollbackAttempts: Int { lock.withLock { attempts } }

    func arm(keeping pairingID: PairingID) {
        lock.withLock { kept = pairingID }
    }

    func shouldFail(_ entry: PairedDevice) -> Bool {
        lock.withLock {
            guard let kept, entry.pairingID != kept else { return false }
            attempts += 1
            return attempts == 1
        }
    }
}
