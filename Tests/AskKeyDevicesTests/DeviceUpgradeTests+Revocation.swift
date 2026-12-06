@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

extension DeviceUpgradeTests {
    func testStorageFailureWhileUpgradeSaveWaitsRejectsEvenAfterRecovery() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 5, count: 16)))
        try seed(mac, on: phone, pair: pair, flagged: true)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.upgradeCommit.rawValue) { await gate.wait() } }
        let messenger = mac.messenger
        let polling = Task { try await messenger.poll() }
        try await gate.waitForArrivals(1)
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .committing)
        let access = mac.messenger.upgradeAccess
        access.invalidateStorage()
        access.setAvailable(true)
        gate.open()
        _ = try? await polling.value
        for task in await messenger.upgradeRetryTasks.values { await task.value }
        XCTAssertNil(h.transport.lastSent(.upgradeCommit, from: mac.id))
    }

    func testFailedRemovalWhileTheOfferOpensKeepsThePairingRevoked() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 5, count: 16)))
        try seed(mac, on: phone, pair: pair, flagged: true)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        let before = phone.store.storedBytes
        let offer = try XCTUnwrap(h.transport.records(in: phone.id).first)
        let access = phone.messenger.upgradeAccess
        // Removal latches and revokes the pairing first; here its list write never happens.
        phone.identity.beforeDecapsulation = { access.revoke(pair) }
        let report = try await phone.poll()
        phone.identity.beforeDecapsulation = nil
        XCTAssertEqual(report.outcomes[offer.recordName], .failed, "the revocation interrupted this batch")
        let retry = try await phone.poll()
        XCTAssertEqual(retry.refusals, [.bindingMismatch])
        XCTAssertEqual(phone.store.storedBytes, before)
        XCTAssertNil(h.transport.lastSent(.upgradeReady, from: phone.id))
    }

    func testIncomingPublicationDoesNotBlockActivePeerOrNextPollWhileOfferSaves() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let active = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 7, count: 16)))
        try seed(phone, on: mac, pair: pair, flagged: false)
        try seed(mac, on: phone, pair: pair, flagged: false)
        _ = try await h.pair(mac, active)
        _ = try await phone.poll()
        let gate = Gate(), completed = Gate()
        defer { gate.open(); completed.open() }
        h.transport.beforeSubmission = { envelope in
            if envelope.kind == Int64(MessageKind.upgradeOffer.rawValue) { await gate.wait() }
        }
        let first = try await active.messenger.sendDeliveryCheck(to: mac.id)
        let polling = Task {
            let batch = try await mac.messenger.poll()
            let second = try await active.messenger.sendDeliveryCheck(to: mac.id)
            let next = try await mac.messenger.poll()
            XCTAssertEqual(batch.outcomes[first.text], .processed)
            XCTAssertEqual(next.outcomes[second.text], .processed)
            await completed.wait()
        }
        try await gate.waitForArrivals(1)
        try await completed.waitForArrivals(1)
        XCTAssertNotNil(try mac.store.loadPairedDeviceList().device(phone.id)?.transaction?.outbox)
        await XCTAssertEqualAsync(await mac.messenger.upgradeRetryTasks.count, 1)
        completed.open()
        gate.open()
        try await polling.value
        for task in await mac.messenger.upgradeRetryTasks.values { await task.value }
        XCTAssertEqual(gate.arrived, 1)
    }
}
