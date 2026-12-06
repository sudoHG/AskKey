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
            gate.open()
            while case let tasks = await device.messenger.upgradeRetryTasks.values, !tasks.isEmpty {
                for task in tasks { await task.value }
            }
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
        while case let tasks = await phone.messenger.upgradeRetryTasks.values, !tasks.isEmpty {
            for task in tasks { await task.value }
        }
        XCTAssertNil(h.transport.lastSent(.upgradeReady, from: phone.id))
        await XCTAssertEqualAsync(await phone.messenger.queuedAdvances, [])
    }
}
