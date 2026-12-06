@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

extension DeviceUpgradeTests {
    /// A poll resends the current step in the background and can receive the peer's reply in the same
    /// pass. The next phase's first step then follows the outstanding save at once, without waiting for
    /// another poll or the 30-second resend spacing.
    func testAnAdvanceBehindAnOutstandingSaveSendsItsStepWhenTheSaveEnds() async throws {
        for platform in [DevicePlatform.iOS, .macOS] {
            let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
            let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 71, count: 16)))
            try seed(mac, on: phone, pair: pair, flagged: false)
            try seed(phone, on: mac, pair: pair, flagged: true)
            _ = try await phone.poll()
            _ = try await mac.poll()
            if platform == .macOS { _ = try await phone.poll() }
            let device = platform == .iOS ? phone : mac, peer = platform == .iOS ? mac : phone
            // The resend of the step this device already sent waits in CloudKit.
            let resent: MessageKind = platform == .iOS ? .cardPublication : .upgradeOffer
            let next: MessageKind = platform == .iOS ? .upgradeReady : .upgradeCommit
            h.clock.advance(by: 31)
            let gate = Gate()
            defer { gate.open() }
            h.transport.beforeSubmission = { if $0.kind == Int64(resent.rawValue) { await gate.wait() } }
            _ = try await device.messenger.poll()
            try await gate.waitForArrivals(1)
            XCTAssertEqual(try device.store.loadPairedDeviceList().device(peer.id)?.phase, platform == .iOS ? .ready : .committing)
            XCTAssertNil(h.transport.lastSent(next, from: device.id), "\(platform)")
            await XCTAssertEqualAsync(await device.messenger.queuedAdvances, [pair])
            // A background push waits, within its budget, until the queued step has gone out.
            let messenger = device.messenger, deadline = h.clock.now().addingTimeInterval(20)
            let settling = Task { await messenger.settleUpgradeSends(until: deadline) }
            gate.open()
            let settled = await settling.value
            XCTAssertTrue(settled, "\(platform)")
            XCTAssertNotNil(h.transport.lastSent(next, from: device.id), "\(platform)")
            await XCTAssertEqualAsync(await device.messenger.queuedAdvances, [])
            h.transport.beforeSubmission = nil
            for _ in 0..<2 {
                _ = try await peer.poll()
                _ = try await device.poll()
            }
            XCTAssertEqual(try mac.store.loadPairedDeviceList().device(phone.id)?.phase, .active, "\(platform)")
            XCTAssertEqual(try phone.store.loadPairedDeviceList().device(mac.id)?.phase, .active, "\(platform)")
        }
    }

    /// The phone's pass resends its card publication, which CloudKit holds, and the Offer it fetches
    /// queues Ready behind it. Returns the gate that holds the publication.
    private func queueReadyBehindAHeldPublication(_ h: DeviceHarness, mac: SimulatedDevice, phone: SimulatedDevice,
                                                  pair: PairingID) async throws -> Gate {
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        h.clock.advance(by: 31)
        let gate = Gate()
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.cardPublication.rawValue) { await gate.wait() } }
        _ = try await phone.messenger.poll()
        try await gate.waitForArrivals(1)
        await XCTAssertEqualAsync(await phone.messenger.queuedAdvances, [pair])
        return gate
    }

    /// Past its deadline a push stops waiting; the queued step still goes out once the save ends.
    func testSettlingStopsAtTheDeadlineAndTheQueuedStepFollowsLater() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 73, count: 16)))
        let gate = try await queueReadyBehindAHeldPublication(h, mac: mac, phone: phone, pair: pair)
        defer { gate.open() }
        let messenger = phone.messenger, deadline = h.clock.now().addingTimeInterval(20)
        let settling = Task { await messenger.settleUpgradeSends(until: deadline) }
        try await Task.sleep(nanoseconds: 20_000_000)
        h.clock.advance(by: 20)
        let settled = await settling.value
        XCTAssertFalse(settled)
        XCTAssertNil(h.transport.lastSent(.upgradeReady, from: phone.id))
        gate.open()
        _ = await messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertNotNil(h.transport.lastSent(.upgradeReady, from: phone.id))
    }

    /// Retries that race the queue's drain send the queued step once, not again within 30 seconds.
    func testRetriesRacingTheDrainSendTheQueuedStepOnce() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 74, count: 16)))
        let gate = try await queueReadyBehindAHeldPublication(h, mac: mac, phone: phone, pair: pair)
        let messenger = phone.messenger
        func readies() -> Int { h.transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.upgradeReady.rawValue) }.count }
        gate.open()
        let retries = (0..<6).map { _ in Task { try? await messenger.retryUpgrades() } }
        // Settle while the retries are still running: whichever of them or the drain claims Ready, settling
        // waits from its preparation through its save.
        let settled = await messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertTrue(settled)
        XCTAssertEqual(readies(), 1)
        for retry in retries { await retry.value }
        _ = await messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertEqual(readies(), 1)
        await XCTAssertEqualAsync(await messenger.queuedAdvances, [])
    }

    /// Review round 5: a step parked while traffic was closed, for a pairing removed since, cannot keep
    /// settling from finishing at every later wake; the next pass drops it and sends nothing.
    func testAParkedStepForARemovedPairingDoesNotHoldSettling() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 75, count: 16)))
        let gate = try await queueReadyBehindAHeldPublication(h, mac: mac, phone: phone, pair: pair)
        let messenger = phone.messenger, access = messenger.upgradeAccess
        access.setAvailable(false)
        gate.open()
        let parked = await messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertFalse(parked)
        await XCTAssertEqualAsync(await messenger.queuedAdvances, [pair])
        access.setAvailable(true)
        _ = try await messenger.removeDevice(mac.id)
        _ = try await phone.poll()
        await XCTAssertEqualAsync(await messenger.queuedAdvances, [])
        let settled = await messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertTrue(settled)
        XCTAssertNil(h.transport.lastSent(.upgradeReady, from: phone.id))
    }

    /// A queued step follows a removal, never the pairing it replaced.
    func testAQueuedAdvanceForARemovedPairingSendsNothing() async throws {
        let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
        let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 72, count: 16)))
        try seed(mac, on: phone, pair: pair, flagged: false)
        try seed(phone, on: mac, pair: pair, flagged: true)
        _ = try await phone.poll()
        _ = try await mac.poll()
        h.clock.advance(by: 31)
        let gate = Gate()
        defer { gate.open() }
        h.transport.beforeSubmission = { if $0.kind == Int64(MessageKind.cardPublication.rawValue) { await gate.wait() } }
        _ = try await phone.messenger.poll()
        try await gate.waitForArrivals(1)
        await XCTAssertEqualAsync(await phone.messenger.queuedAdvances, [pair])
        _ = try await phone.messenger.removeDevice(mac.id)
        gate.open()
        _ = await phone.messenger.settleUpgradeSends(until: .distantFuture)
        XCTAssertNil(h.transport.lastSent(.upgradeReady, from: phone.id))
        await XCTAssertEqualAsync(await phone.messenger.queuedAdvances, [])
    }
}
