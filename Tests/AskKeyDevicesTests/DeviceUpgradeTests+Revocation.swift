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
        h.clock.advance(by: 31)
        try await phone.messenger.consentToUpgrade(peer: mac.id, pairingID: pair, reason: "Upgrade")
        _ = try await mac.poll()
        XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .authorizing)
        h.clock.advance(by: 31)
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.upgradeCommit.rawValue) { await gate.wait() } }
        let sending = Task { try await mac.messenger.consentToUpgrade(peer: phone.id, pairingID: pair, reason: "Upgrade") }
        try await gate.waitForArrivals(1)
        let access = mac.messenger.upgradeAccess
        access.invalidateStorage()
        access.setAvailable(true)
        gate.open()
        await XCTAssertThrowsErrorAsync(try await sending.value)
        XCTAssertNil(h.transport.lastSent(.upgradeCommit, from: mac.id))
    }

    func testFailedRemovalWhileConsentIsOpenKeepsThePairingRevoked() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 5, count: 16)))
        try seed(mac, on: phone, pair: pair, flagged: true)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        _ = try await phone.poll()
        let before = phone.store.storedBytes
        let messenger = phone.messenger, peer = mac.id
        phone.store.failNextSaves(1)
        phone.identity.duringApprovalPrompt = {
            do {
                _ = try await messenger.removeDevice(peer)
                XCTFail("removal should fail at the list write")
            } catch { XCTAssertTrue(error is CocoaError) }
        }
        await XCTAssertThrowsErrorAsync(try await messenger.consentToUpgrade(peer: peer, pairingID: pair, reason: "Upgrade")) {
            XCTAssertEqual($0 as? DeviceMessageRefusal, .bindingMismatch)
        }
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
