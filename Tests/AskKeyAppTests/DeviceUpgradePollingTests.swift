import AskKeyDevicesTestSupport
import AskKeyTestSupport
import CloudKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Real-device acceptance of #384: after the Mac sent its upgrade Offer it made
/// no CloudKit request for 20 minutes. The poll after the Offer waited on a
/// CloudKit operation that the system held back (CloudKit's default quality
/// of service is discretionary, with a seven-day resource timeout), and every
/// later poll, timer or Devices visit joined that wait.
@MainActor
final class DeviceUpgradePollingTests: XCTestCase {
    func testEveryDeviceOperationIsNonDiscretionaryAndBounded() throws {
        let operations: [CKDatabaseOperation] = [
            CKFetchRecordZoneChangesOperation(), CKModifyRecordsOperation(), CKFetchRecordsOperation(),
            CKFetchRecordZonesOperation(), CKModifyRecordZonesOperation(), CKFetchSubscriptionsOperation(),
            CKModifySubscriptionsOperation(),
        ]
        for operation in operations {
            XCTAssertNotEqual(operation.qualityOfService, .userInitiated)
            // Never read the configuration's container here: without one it resolves the default container.
            CloudKitContainerService.configure(operation)
            XCTAssertEqual(operation.qualityOfService, .userInitiated)
            XCTAssertEqual(operation.configuration.qualityOfService, .userInitiated)
            XCTAssertEqual(operation.configuration.timeoutIntervalForRequest, 30)
            XCTAssertEqual(operation.configuration.timeoutIntervalForResource, 60)
        }
        // Every operation goes through the one place that configures it.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(
            "Sources/AskKeyDevices/CloudKit/CloudKitContainerService.swift"), encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "database.add(").count, 2)
        XCTAssertEqual(source.components(separatedBy: "submission.submit { add(operation) }").count, 5)
    }

    /// The observed sequence: a push brings the iPhone's card, the Mac sends its
    /// Offer, and the next request does not answer. The bounded request fails,
    /// the 30-second poll fetches again, a gate that closed behind the
    /// coordinator's back is rechecked instead of skipped, and the iPhone's
    /// Ready, sent before it could expire, completes the upgrade on its own.
    func testPollingResumesAfterTheOfferAndTheUpgradeFinishesWithoutTheUser() async throws {
        let h = try DeviceCoordinatorHarness(automaticPolling: true)
        defer { try? h.close() }
        let phone = h.phone
        try h.seedLegacyPairing(try XCTUnwrap(PairingID(rawValue: Data(repeating: 33, count: 16))))
        let fetches = Counter(), hold = Counter(), released = ManualAccountRetryWait()
        h.backend.beforeFetch = {
            fetches.increment()
            guard hold.take() else { return }
            try await released.wait(0)
            throw DeviceTransportError.networkUnavailable
        }
        func pollPhone() async throws {
            _ = try await phone.messenger.poll()
            for task in await phone.messenger.upgradeRetryTasks.values { await task.value }
        }
        func passPoll() async throws {
            let before = fetches.value
            try await h.waitUntil { h.script.pollSleep.isWaiting }
            h.script.pollSleep.pass()
            try await h.waitUntil { fetches.value > before }
        }

        await h.coordinator.launch()
        XCTAssertNotNil(h.coordinator.upgradePollTask)
        try await pollPhone()
        h.coordinator.handleRemoteNotification(FakeDeviceServicesBackend.pushHint(for: try XCTUnwrap(h.macDeviceID)))
        try await h.waitUntil { h.coordinator.devices.first?.phase == .offered && h.macSent(.upgradeOffer).count == 1 }

        // The next request is held back, as CloudKit held the real one.
        hold.arm()
        try await passPoll()
        try await h.waitUntil { released.isWaiting }
        let stalled = fetches.value
        let opening = Task { await h.coordinator.devicesOpened() }
        try await h.waitUntil { h.coordinator.pollRequested }
        XCTAssertEqual(fetches.value, stalled, "opening Devices joins the held poll")
        // CloudKit now ends the request after a bounded wait, and the joined poll fetches again.
        released.pass()
        await opening.value
        XCTAssertGreaterThan(fetches.value, stalled)
        XCTAssertTrue(h.script.loggedEvents.contains(.pollFailed))
        h.clock.advance(by: 60)
        try await passPoll()

        // A gate closed without telling the coordinator is checked again, not skipped.
        h.vault.deviceAccess.invalidateAccount()
        try await h.waitUntil { h.script.pollSleep.isWaiting }
        h.script.pollSleep.pass()
        try await h.waitUntil { h.script.loggedEvents.contains(.pollSkippedGateClosed) }
        // The recheck reopens traffic and restarts the 30-second poll.
        try await h.waitUntil {
            h.coordinator.account == .available && h.coordinator.upgradePollTask != nil && h.coordinator.pollTask == nil
        }
        XCTAssertTrue(h.script.loggedEvents.contains(.gateClosed(.accountCheck)))
        XCTAssertTrue(h.script.loggedEvents.contains(.gateReopened))

        // Five minutes after the Offer the iPhone answers, then each side finishes on its own.
        h.clock.advance(by: 180)
        try await pollPhone()
        try await passPoll()
        try await h.waitUntil { h.coordinator.devices.first?.phase == .committing }
        try await pollPhone()
        try await passPoll()
        try await h.waitUntil { h.coordinator.devices.first?.phase == .active }
        XCTAssertFalse(h.script.loggedEvents.contains(.messageRefused(.expired)))
        XCTAssertTrue(h.script.authenticationReasons.isEmpty)
        try await h.waitUntil { h.coordinator.upgradePollTask == nil }
    }
}

/// A count that hook closures on other executors share, and a one-shot flag.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var armed = false

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func arm() { lock.withLock { armed = true } }

    func take() -> Bool {
        lock.withLock {
            defer { armed = false }
            return armed
        }
    }
}
