import AskKeyBroker
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// An iCloud account check that failed for now is made again (#376): after
/// a backoff, on a wake or a screen unlock, and when the network path
/// becomes satisfied. Only while the device services exist.
@MainActor
final class DeviceCoordinatorAccountRecheckTests: AskKeyAppTestCase {
    private var harness: DeviceCoordinatorHarness!

    override func setUp() async throws {
        harness = try DeviceCoordinatorHarness()
        await harness.coordinator.launch()
    }

    override func tearDown() async throws {
        try harness?.close()
        harness = nil
    }

    private var retry: ManualAccountRetryWait { harness.script.accountRetry }
    private var network: FakeNetworkPath { harness.script.network }
    private var recheck: AccountRecheck { harness.coordinator.accountRecheck }

    private var activeGeneration: UInt64? {
        guard let row = harness.coordinator.devices.first else { return nil }
        return harness.vault.approvalRequests.activeApproverGeneration(pairingID: row.pairingID.rawValue)
    }

    func testSecondNotificationRevokesWhileFirstAccountAnswerIsSuspended() async throws {
        try await harness.pairApprover()
        let backend = harness.backend, coordinator = harness.coordinator
        coordinator.start()
        await coordinator.launchTask?.value
        let access = harness.vault.deviceAccess
        let permit = try access.permit()
        let first = SyntheticLatch(), second = SyntheticLatch()
        let before = backend.accountChecks
        backend.accountAnswerGate = {
            if backend.accountChecks == before + 1 { await first.wait() }
            else { await second.wait() }
        }
        backend.signalAccountChange()
        XCTAssertFalse(permit.isValid)
        XCTAssertNil(activeGeneration)
        try await harness.waitUntil { backend.accountChecks == before + 1 }
        let epoch = access.generation
        backend.accountState = .noAccount
        backend.signalAccountChange()
        XCTAssertGreaterThan(access.generation, epoch)
        try await harness.waitUntil { backend.accountChecks == before + 2 }
        await second.open()
        try await harness.waitUntil { coordinator.account == .noAccount }
        await first.open()
        await coordinator.refresh()
        XCTAssertNil(activeGeneration)
        XCTAssertThrowsError(try access.token())
    }

    func testUnauthenticatedFetchClosesBrokerAndTrafficBeforeRecheckAnswers() async throws {
        try await harness.pairApprover()
        let access = harness.vault.deviceAccess, backend = harness.backend
        let permit = try access.permit()
        let gate = SyntheticLatch(), before = backend.accountChecks
        backend.beforeFetch = { throw DeviceTransportError.notAuthenticated }
        backend.accountAnswerGate = { await gate.wait() }
        let poll = Task { await harness.coordinator.pollOnce() }
        try await harness.waitUntil { backend.accountChecks > before }
        XCTAssertFalse(permit.isValid)
        XCTAssertNil(activeGeneration)
        backend.beforeFetch = nil
        await gate.open()
        await poll.value
        try await harness.waitUntil { self.activeGeneration != nil }
        XCTAssertNotNil(activeGeneration)
        XCTAssertFalse(permit.invalidateFailingAccount())
    }

    func testSameAccountRecheckOvertakesAFailedProbe() async throws {
        try await checkOverlappingRecovery(probeFailure: true)
    }

    func testSameAccountRecheckOvertakesAuthenticationFailureNotification() async throws {
        try await checkOverlappingRecovery(probeFailure: false)
    }

    private func checkOverlappingRecovery(probeFailure: Bool) async throws {
        try await harness.pairApprover()
        let coordinator = harness.coordinator, backend = harness.backend, access = harness.vault.deviceAccess
        let firstGeneration = try XCTUnwrap(activeGeneration)
        let old = try harness.submitRead()
        try await harness.waitForRequests(1)
        await coordinator.startPairing()
        guard case .showingQRCode = coordinator.pairing else { return XCTFail("expected an open session") }
        let gate = SyntheticLatch(), before = backend.accountChecks
        if probeFailure { backend.accountState = .temporarilyUnavailable }
        backend.accountAnswerGate = { await gate.wait() }
        let first = Task { await coordinator.refreshAccount() }
        try await harness.waitUntil { backend.accountChecks > before }
        if probeFailure {
            access.accountProbeFailure(for: coordinator.accountCheck)()
        } else {
            // Hold back the main-actor notification while the newer check wins.
            access.onAuthenticationFailure { _ in }
            access.reportAuthenticationFailure(in: access.generation)
        }
        XCTAssertNil(activeGeneration)
        backend.accountState = .available(userRecordName: "_synthetic-account-1")
        backend.accountAnswerGate = nil
        await coordinator.refreshAccount()
        await gate.open()
        await first.value
        XCTAssertEqual(coordinator.account, .available)
        XCTAssertNotEqual(try XCTUnwrap(activeGeneration), firstGeneration)
        XCTAssertEqual(coordinator.remoteRequests[old.requestID]?.phase, .stayingOnMac)
        XCTAssertEqual(coordinator.remoteRequests[old.requestID]?.entries.count, 0)
        XCTAssertEqual(coordinator.pairing, .failed(.iCloudUnavailable))
        let next = try harness.submitRead(command: ["/usr/bin/true", "--new"])
        try await harness.waitForRequests(2)
        XCTAssertEqual(coordinator.remoteRequests[next.requestID]?.phase, .sent)
    }

    func testIdleAuthenticationRecoveryPublishesExpiredDeliveryCheckWithoutPolling() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator, access = harness.vault.deviceAccess
        let id = try XCTUnwrap(coordinator.devices.first?.id)
        await coordinator.sendDeliveryCheck(to: id)
        guard case .pending(let sentAt) = coordinator.devices.first?.lastDeliveryCheck else {
            return XCTFail("expected a pending delivery check")
        }
        XCTAssertNil(coordinator.deliveryPollTask)
        XCTAssertNil(coordinator.upgradePollTask)
        harness.backend.beforeFetch = { XCTFail("recovery should only reconcile local checks") }
        let gate = SyntheticLatch(), before = harness.backend.accountChecks
        harness.backend.accountAnswerGate = { await gate.wait() }
        access.reportAuthenticationFailure(in: access.generation)
        try await harness.waitUntil { self.harness.backend.accountChecks > before }
        harness.clock.advance(by: MessageKind.deliveryCheckLifetime)
        await gate.open()
        try await harness.waitUntil { coordinator.devices.first?.lastDeliveryCheck == .noReply(sentAt: sentAt) }
        XCTAssertEqual(coordinator.account, .available)
    }

    func testRecoveryBeforeCheckExpiryWakesAtOriginalDeadlineWithoutFetching() async throws {
        try await harness.pairPhone()
        let coordinator = harness.coordinator
        let id = harness.phone.deviceID
        let other = try SimulatedPairingPhone(transport: harness.transport, clock: harness.clock)
        try await harness.pair(other, name: "Other phone")
        await coordinator.sendDeliveryCheck(to: id)
        harness.clock.advance(by: 20)
        await coordinator.sendDeliveryCheck(to: other.deviceID)
        func result(_ peer: DeviceID) -> DeliveryCheckResult? {
            coordinator.devices.first { $0.id == peer }?.lastDeliveryCheck
        }
        guard case .pending(let sentAt) = result(id), case .pending(let later) = result(other.deviceID) else {
            return XCTFail("expected a pending delivery check")
        }
        let originalWait = coordinator.deliveryExpiryTask
        harness.backend.accountState = .temporarilyUnavailable
        await coordinator.refreshAccount()
        await originalWait?.value
        harness.clock.advance(by: DeviceCoordinator.deliveryPollDuration + 1)
        harness.backend.beforeFetch = { XCTFail("deadline reconciliation must stay local") }
        harness.backend.accountState = .available(userRecordName: "_synthetic-account-1")
        await coordinator.refreshAccount()
        XCTAssertNil(coordinator.deliveryPollTask)
        let deadline = sentAt.addingTimeInterval(MessageKind.deliveryCheckLifetime)
        XCTAssertEqual(coordinator.deliveryExpiry, deadline)
        XCTAssertEqual(result(id), .pending(sentAt: sentAt))
        let wake = try XCTUnwrap(coordinator.deliveryExpiryTask)
        try await harness.waitUntil { self.harness.script.deliveryCheckWait.isWaiting }
        harness.clock.advance(by: deadline.timeIntervalSince(harness.clock.now()))
        harness.script.deliveryCheckWait.pass()
        await wake.value
        XCTAssertEqual(result(id), .noReply(sentAt: sentAt))
        XCTAssertEqual(result(other.deviceID), .pending(sentAt: later))
        let next = try XCTUnwrap(coordinator.deliveryExpiryTask)
        let laterDeadline = later.addingTimeInterval(MessageKind.deliveryCheckLifetime)
        XCTAssertEqual(coordinator.deliveryExpiry, laterDeadline)
        harness.clock.advance(by: laterDeadline.timeIntervalSince(harness.clock.now()))
        harness.script.deliveryCheckWait.pass()
        await next.value
        XCTAssertEqual(result(other.deviceID), .noReply(sentAt: later))
        XCTAssertNil(coordinator.deliveryExpiryTask)
        XCTAssertNil(coordinator.deliveryPollTask)
    }

    func testReopeningWaitsForListedDevicesBeforeActivatingBrokerApprovers() async throws {
        try await harness.pairApprover()
        let coordinator = harness.coordinator
        let services = try XCTUnwrap(coordinator.services)
        let store = SuspendedListRead(try await services.registry.list())
        defer { store.resume() }
        services.messenger = coordinator.makeMessenger(identity: services.identity, registry: PairedDeviceRegistry(store: store),
                                                       inbox: services.inbox, clock: harness.clock)
        harness.vault.deviceAccess.invalidateAccount()
        coordinator.listedDevices = []
        let reopening = Task { await coordinator.refreshAccount() }
        try await harness.waitUntil { store.waiting }
        XCTAssertNil(activeGeneration)
        XCTAssertFalse(coordinator.approversLoaded)
        store.resume()
        await reopening.value
        XCTAssertTrue(coordinator.hasActiveApprover)
        let eligible = try harness.submitRead()
        try await harness.waitForRequests(1)
        XCTAssertEqual(coordinator.remoteRequests[eligible.requestID]?.phase, .sent)
    }

    /// A paired Mac whose account check at launch fails for now, as at a
    /// login launch before the network is up.
    private func relaunchWithTemporaryFailure() async throws {
        try await harness.pairApprover()
        harness.backend.accountState = .temporarilyUnavailable
        await harness.relaunch()
        XCTAssertEqual(harness.coordinator.account, .temporarilyUnavailable)
        XCTAssertNil(activeGeneration, "the approvers are suspended")
    }

    /// Lets the backoff's wait pass and waits for the check it makes.
    private func passRetry(file: StaticString = #filePath, line: UInt = #line) async throws {
        let task = try XCTUnwrap(recheck.retryTask, "a check is scheduled", file: file, line: line)
        retry.pass()
        await task.value
    }

    func testATemporaryFailureIsCheckedAgainAfterTheBackoffAndTheApproversComeBack() async throws {
        try await relaunchWithTemporaryFailure()
        let checks = harness.backend.accountChecks
        let earlier = try harness.submitRead()
        XCTAssertEqual(harness.backend.accountChecks, checks, "nothing is checked before the wait passes")

        try await passRetry()
        XCTAssertEqual(harness.backend.accountChecks, checks + 1)
        XCTAssertEqual(harness.coordinator.account, .temporarilyUnavailable)

        harness.backend.accountState = .available(userRecordName: "_synthetic-account-1")
        try await passRetry()
        XCTAssertEqual(harness.backend.accountChecks, checks + 2)
        XCTAssertEqual(retry.elapsed, [10, 20])
        XCTAssertEqual(harness.coordinator.account, .available)
        XCTAssertNil(recheck.retryTask, "the backoff ends")
        XCTAssertNotNil(activeGeneration, "the approvers are active again")
        guard case .reached = try XCTUnwrap(harness.coordinator.devices.first).reachability else {
            return XCTFail("the iPhone is reachable again")
        }

        let later = try harness.submitRead(command: ["/usr/bin/true", "--later"])
        try await harness.waitForRequests(1)
        let requests = try await harness.phoneRequests()
        XCTAssertEqual(requests.count, 1, "only the later request goes to the iPhone")
        XCTAssertEqual(harness.coordinator.remoteRequests[earlier.requestID]?.phase, .stayingOnMac)
        XCTAssertEqual(harness.coordinator.remoteRequests[later.requestID]?.phase, .sent)
    }

    func testTheBackoffDoublesUpToFiveMinutesAndEndsWithTheServices() async throws {
        try await relaunchWithTemporaryFailure()
        for _ in 0..<7 { try await passRetry() }
        XCTAssertEqual(retry.elapsed, [10, 20, 40, 80, 160, 300, 300])
        XCTAssertEqual(harness.coordinator.account, .temporarilyUnavailable)
        XCTAssertEqual(network.running, 1)

        let retryTask = try XCTUnwrap(recheck.retryTask)
        let networkTask = try XCTUnwrap(recheck.networkTask)
        // Not `stopForLocalErase`, whose removal of the inbox checks the account once more, whenever its task runs.
        harness.coordinator.stop()
        await retryTask.value
        await networkTask.value
        XCTAssertFalse(retry.isWaiting, "the wait is cancelled")
        XCTAssertEqual(network.running, 0, "the network-path monitor stops with the services")

        let checks = harness.backend.accountChecks
        harness.coordinator.screenDidUnlockOrWake()
        network.becomeSatisfied()
        retry.pass()
        XCTAssertNil(recheck.retryTask)
        XCTAssertNil(recheck.checkTask)
        XCTAssertEqual(harness.backend.accountChecks, checks, "nothing checks the account once the services stopped")
    }

    func testWakeUnlockAndASatisfiedNetworkPathEachCheckAgain() async throws {
        try await relaunchWithTemporaryFailure()
        let backoff = try XCTUnwrap(recheck.retryTask)
        let backend = harness.backend
        var checks = backend.accountChecks

        // The App calls this on a wake and on a screen unlock.
        harness.coordinator.screenDidUnlockOrWake()
        await recheck.checkTask?.value
        XCTAssertEqual(backend.accountChecks, checks + 1, "a wake checks again")
        harness.coordinator.screenDidUnlockOrWake()
        await recheck.checkTask?.value
        XCTAssertEqual(backend.accountChecks, checks + 2, "an unlock checks again")
        XCTAssertEqual(recheck.retryTask, backoff, "the backoff keeps its schedule")

        // A wake and an unlock together make one check.
        checks = backend.accountChecks
        let latch = SyntheticLatch()
        backend.accountAnswerGate = { await latch.wait() }
        harness.coordinator.screenDidUnlockOrWake()
        harness.coordinator.screenDidUnlockOrWake()
        let joined = try XCTUnwrap(recheck.checkTask)
        await latch.open()
        await joined.value
        backend.accountAnswerGate = nil
        XCTAssertEqual(backend.accountChecks, checks + 1)

        checks = backend.accountChecks
        backend.accountState = .available(userRecordName: "_synthetic-account-1")
        network.becomeSatisfied()
        try await harness.waitUntil { backend.accountChecks == checks + 1 }
        await recheck.checkTask?.value
        XCTAssertEqual(harness.coordinator.account, .available, "a satisfied network path checks again")
        XCTAssertNotNil(activeGeneration)
        XCTAssertNil(recheck.retryTask)

        harness.coordinator.screenDidUnlockOrWake()
        XCTAssertNil(recheck.checkTask, "an available account is not checked again")
        XCTAssertEqual(backend.accountChecks, checks + 1)
    }

    func testAWaitThatEndsDuringATriggersCheckLeavesTheNextWaitScheduled() async throws {
        try await harness.pairApprover()
        let coordinator = harness.coordinator
        let backend = harness.backend
        // A poll is out when the account becomes unavailable for now.
        let fetching = SyntheticLatch()
        let gate = SyntheticLatch()
        backend.beforeFetch = {
            await fetching.open()
            await gate.wait()
        }
        let poll = Task { await coordinator.refresh() }
        await fetching.wait()
        backend.accountState = .temporarilyUnavailable
        await coordinator.refreshAccount()
        let backoff = try XCTUnwrap(recheck.retryTask)

        // A wake checks again, finds the wait pending and joins the poll.
        let checks = backend.accountChecks
        coordinator.screenDidUnlockOrWake()
        let check = try XCTUnwrap(recheck.checkTask)
        try await harness.waitUntil { coordinator.pollRequested }
        XCTAssertEqual(backend.accountChecks, checks + 1)
        XCTAssertEqual(recheck.retryTask, backoff)

        // The wait ends while that check is out and joins it.
        retry.pass()
        try await harness.waitUntil { coordinator.accountRecheck.retryTask == nil }
        backend.beforeFetch = nil
        await gate.open()
        await check.value
        await backoff.value
        await poll.value

        let next = try XCTUnwrap(recheck.retryTask, "the backoff goes on")
        retry.pass()
        await next.value
        XCTAssertEqual(retry.elapsed, [10, 20], "at the interval it reached")
        XCTAssertEqual(coordinator.account, .temporarilyUnavailable)
    }

    func testWithoutAnIdentityNothingChecksTheAccount() async throws {
        harness.backend.accountState = .temporarilyUnavailable
        await harness.coordinator.devicesOpened()
        harness.coordinator.screenDidUnlockOrWake()
        network.becomeSatisfied()
        retry.pass()
        XCTAssertEqual(harness.backend.accountChecks, 0)

        // A first pairing checks the account once, as the person asked, and
        // stores nothing when it is unavailable for now.
        await harness.coordinator.startPairing()
        XCTAssertEqual(harness.coordinator.pairing, .failed(.accountUnavailable(.temporarilyUnavailable)))
        XCTAssertFalse(harness.coordinator.hasIdentity)
        let checks = harness.backend.accountChecks
        harness.coordinator.screenDidUnlockOrWake()
        network.becomeSatisfied()
        XCTAssertEqual(harness.backend.accountChecks, checks)
        XCTAssertNil(recheck.retryTask)
        XCTAssertNil(recheck.checkTask)
        XCTAssertNil(recheck.networkTask)
        XCTAssertEqual(network.started, 0, "no network-path monitor without an identity")
        XCTAssertTrue(retry.elapsed.isEmpty)
        XCTAssertEqual(harness.script.pushRegistrations, 0)
    }
}

private final class SuspendedListRead: PairedDeviceListStore, @unchecked Sendable {
    private let list: PairedDeviceList
    private let condition = NSCondition()
    private var reading = false
    private var resumed = false

    init(_ list: PairedDeviceList) { self.list = list }
    var waiting: Bool { condition.withLock { reading && !resumed } }

    func loadPairedDeviceList() throws -> PairedDeviceList {
        condition.withLock {
            reading = true
            while !resumed { condition.wait() }
            return list
        }
    }

    func resume() {
        condition.withLock {
            resumed = true
            condition.broadcast()
        }
    }

    func savePairedDeviceList(_ list: PairedDeviceList) throws { XCTFail("unexpected write during reopening") }
}
