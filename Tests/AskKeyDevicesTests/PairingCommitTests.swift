@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

final class PairingCommitTests: XCTestCase {
    func testPublishedUndoRebindsOnlyToItsOriginalAccountOwnerPeerCardAndPairingID() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        for (local, peer) in [(mac, phone), (phone, mac)] {
            let access = local.messenger.upgradeAccess
            let commit = try await XCTUnwrapAsync(await local.messenger.session?.commit)
            access.invalidateStorage()
            access.setAvailable(true)
            let permit = try access.permit()
            let pin = try await XCTUnwrapAsync(try await local.entry(for: peer))
            var installed = try PairedDeviceList(devices: [pin])
            installed.listAccount = commit.account
            var foreign = installed
            foreign.listAccount = "other-account"
            access.observed(foreign, owner: local.card)
            XCTAssertFalse(commit.allowsUndo(with: permit))
            access.observed(installed, owner: peer.card)
            XCTAssertFalse(commit.allowsUndo(with: permit))

            let otherCard = try DeviceCard.make(identity: peer.identity, platform: peer.platform,
                                                createdAt: harness.clock.now().addingTimeInterval(1))
            let otherPair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 17, count: 16)))
            for (card, id) in [(otherCard, pin.pairingID), (pin.card, otherPair)] {
                var replaced = installed
                try replaced.apply(.add(PairedDevice(card: card, pairingID: id, displayName: pin.displayName, pairedAt: pin.pairedAt)))
                access.observed(replaced, owner: local.card)
                XCTAssertFalse(commit.allowsUndo(with: permit))
                XCTAssertTrue(commit.isWritten)
            }
            access.observed(installed, owner: local.card)
            XCTAssertTrue(commit.allowsUndo(with: permit))
        }
    }

    func testConfirmationCanBeRetriedAfterMessageSigningFailsOnEitherDevice() async throws {
        for platform in [DevicePlatform.macOS, .iOS] {
            let harness = DeviceHarness()
            let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
            let last = platform == .macOS ? mac : phone
            let other = platform == .macOS ? phone : mac
            let old = try await replacement(harness, mac: mac, phone: phone, last: last)
            let sent = harness.transport.sentEnvelopes.count
            last.identity.messageSigningError = .authenticationUnavailable
            do { try await last.confirm(); XCTFail("sealing should fail") }
            catch DeviceIdentityError.authenticationUnavailable {}
            XCTAssertEqual(harness.transport.sentEnvelopes.count, sent)
            await XCTAssertEqualAsync(try await last.entry(for: other)?.pairingID, old)
            last.identity.messageSigningError = nil
            try await last.messenger.confirmPairing(approvalReason: "Retry")
            let new = try await XCTUnwrapAsync(await last.pairingID())
            XCTAssertNotEqual(new, old)
            try await other.poll()
            await XCTAssertEqualAsync(try await other.entry(for: last)?.pairingID, new)
        }
    }

    func testIdleDeadlineReleasesCurrentAndRetiredSessionsAndKeepsThePairedPhase() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
        try await harness.pair(mac, phone)
        harness.clock.advance(by: 60)
        try await harness.pair(mac, phone)
        let latest = await mac.phase()
        let phonePhase = await phone.phase()
        let permit = try mac.messenger.upgradeAccess.permit()
        let windows = mac.messenger.undoWindows
        let before = harness.clock.now()
        XCTAssertEqual(windows.live(at: before, permit: permit, owner: mac.card).count, 2)
        harness.clock.advance(by: 540)
        let firstDeadline = ContinuousClock.now + .seconds(3)
        while windows.live(at: before, permit: permit, owner: mac.card).count != 1 {
            guard ContinuousClock.now < firstDeadline else { return XCTFail("retired session outlived its deadline") }
            await Task.yield()
        }
        await XCTAssertNotNilAsync(await mac.messenger.session)
        harness.clock.advance(by: 60)
        let timeout = ContinuousClock.now + .seconds(3)
        while await mac.messenger.session != nil || !windows.live(at: before, permit: permit, owner: mac.card).isEmpty {
            guard ContinuousClock.now < timeout else { return XCTFail("idle expiry did not release the sessions") }
            await Task.yield()
        }
        while await phone.messenger.session != nil {
            guard ContinuousClock.now < timeout else { return XCTFail("phone retained its session") }
            await Task.yield()
        }
        await XCTAssertEqualAsync(await mac.phase(), latest)
        await XCTAssertEqualAsync(await phone.phase(), phonePhase)
    }

    /// Pair again with one side holding the other's confirmation before signing its own.
    private func replacement(_ harness: DeviceHarness, mac: SimulatedDevice, phone: SimulatedDevice,
                             last: SimulatedDevice) async throws -> PairingID {
        try await harness.pair(mac, phone)
        let original = try await XCTUnwrapAsync(await last.pairingID())
        let qr = try await mac.startPairing(displayName: "Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Phone")
        try await mac.poll()
        try await phone.poll()
        try await mac.poll()
        try await (last === mac ? phone : mac).confirm()
        try await last.poll()
        return original
    }

    func testEachSideWaitsForSuccessfulLocalSubmissionBeforeReplacingThePin() async throws {
        for platform in [DevicePlatform.macOS, .iOS] {
            let harness = DeviceHarness()
            let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
            let (last, peer) = platform == .macOS ? (mac, phone) : (phone, mac)
            let old = try await replacement(harness, mac: mac, phone: phone, last: last)
            harness.transport.failNextSends(with: [.networkUnavailable])
            try await last.confirm()
            await XCTAssertEqualAsync(try await last.entry(for: peer)?.pairingID, old)
            XCTAssertFalse(last.messenger.upgradeAccess.isRevoked(old))
            await XCTAssertNilAsync(await last.pairingID())
            try await last.messenger.advanceTimers()
            let new = try await XCTUnwrapAsync(await last.pairingID())
            XCTAssertNotEqual(new, old)
            XCTAssertTrue(last.messenger.upgradeAccess.isRevoked(old))
            try await peer.poll()
            await XCTAssertEqualAsync(try await peer.entry(for: last)?.pairingID, new)
        }
    }

    func testCancelOrAccountInterruptionBeforeSubmissionKeepsOldPin() async throws {
        for accountInterruption in [false, true] {
            let harness = DeviceHarness(), gate = Gate()
            defer { gate.open() }
            let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
            let old = try await replacement(harness, mac: mac, phone: phone, last: mac)
            harness.transport.beforeSubmission = { envelope in
                if envelope.kind == Int64(MessageKind.pairingConfirmation.rawValue) { await gate.wait() }
            }
            let confirming = Task { try await mac.confirm() }
            try await gate.waitForArrivals(1)
            let access = mac.messenger.upgradeAccess
            if accountInterruption {
                access.invalidateAccount()
                await mac.messenger.abandonPairingForAccountChange()
            } else {
                await mac.messenger.cancelPairing()
            }
            gate.open()
            try await confirming.value
            if accountInterruption { access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true } }
            try await mac.messenger.advanceTimers()
            await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, old)
            XCTAssertFalse(access.isRevoked(old))
            XCTAssertEqual(harness.transport.lastSent(.pairingCancellation, from: mac.id) == nil, accountInterruption)
            try await phone.poll()
            await XCTAssertEqualAsync(try await phone.entry(for: mac)?.pairingID, old)
        }
    }

    func testRetiredCancellationRequiresOriginalAccountWindowAndExactPin() async throws {
        enum Mismatch: CaseIterable { case account, expiry, replacement }
        for mismatch in Mismatch.allCases {
            let harness = DeviceHarness()
            let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
            let qr = try await mac.startPairing(displayName: "Mac")
            try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Phone")
            try await mac.poll()
            try await phone.poll()
            try await mac.poll()
            harness.transport.delaying(.pairingConfirmation, from: mac.id)
            try await mac.confirm()
            try await phone.confirm()
            try await mac.poll()
            let original = try await XCTUnwrapAsync(await mac.pairingID())
            await phone.messenger.cancelPairing()
            let notice = try XCTUnwrap(harness.transport.lastSent(.pairingCancellation, from: phone.id))
            try await harness.transport.deleteMessages([notice.recordName], from: mac.id)
            let access = mac.messenger.upgradeAccess
            access.invalidateAccount()
            await mac.messenger.abandonPairingForAccountChange()
            access.finishRecheck(access.beginRecheck(), account: mismatch == .account ? "another-account" : "synthetic-account") { true }
            var expected = original
            switch mismatch {
            case .account: break
            case .expiry: harness.clock.advance(by: 10 * 60)
            case .replacement:
                harness.transport.interceptor = nil
                try await harness.pair(mac, phone)
                expected = try await XCTUnwrapAsync(await mac.pairingID())
                XCTAssertNotEqual(expected, original)
            }
            harness.transport.insert(notice, intoInboxOf: mac.id)
            try await mac.poll()
            await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, expected)
            XCTAssertFalse(access.isRevoked(expected))
        }
    }

    func testCancellationWhileRegistryIsBusyPreventsTheReplacementWrite() async throws {
        let harness = DeviceHarness(), store = GatedListStore()
        let mac = try SimulatedDevice(identity: SoftwareDeviceIdentity(), store: InMemoryPairedDeviceListStore(),
                                      platform: .macOS, harness: harness, registryStore: store)
        let phone = try harness.makeDevice(.iOS)
        let old = try await replacement(harness, mac: mac, phone: phone, last: mac)
        store.closeGate()
        defer { store.openGate() }
        let rename = Task {
            try await mac.messenger.registry.apply(.rename(phone.id, pairingID: old, displayName: "Renamed"))
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while !store.isWaiting, .now < deadline { await Task.yield() }
        XCTAssertTrue(store.isWaiting)
        let confirm = Task { try await mac.confirm() }
        while await mac.messenger.session?.commit == nil, .now < deadline { await Task.yield() }
        await XCTAssertNotNilAsync(await mac.messenger.session?.commit)
        await mac.messenger.cancelPairing()
        store.openGate()
        _ = try await rename.value
        try await confirm.value
        await XCTAssertEqualAsync(try await mac.entry(for: phone)?.pairingID, old)
        XCTAssertFalse(mac.messenger.upgradeAccess.isRevoked(old))
        XCTAssertNotNil(harness.transport.lastSent(.pairingCancellation, from: mac.id))
    }

    func testReopenedPhoneMessengerCanOnlyUndoUnderOriginalAccount() async throws {
        let harness = DeviceHarness()
        let mac = try harness.makeDevice(.macOS), phone = try harness.makeDevice(.iOS)
        let qr = try await mac.startPairing(displayName: "Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Phone")
        try await mac.poll()
        try await phone.poll()
        try await mac.poll()
        try await mac.confirm()
        try await phone.poll()
        try await phone.confirm()
        let pin = try await XCTUnwrapAsync(await phone.pairingID())
        await mac.messenger.cancelPairing()
        let notice = try XCTUnwrap(harness.transport.lastSent(.pairingCancellation, from: mac.id))
        let access = phone.messenger.upgradeAccess
        access.invalidateAccount()
        let registry = await phone.messenger.registry
        let reopened = DeviceMessenger(identity: phone.identity, platform: .iOS, registry: registry,
                                       transport: harness.transport, clock: harness.clock, upgradeAccess: access,
                                       retainingUndoFrom: phone.messenger)
        access.finishRecheck(access.beginRecheck(), account: "another-account") { true }
        _ = try await reopened.poll()
        await XCTAssertEqualAsync(try await reopened.pairedDevices().first?.pairingID, pin)
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        harness.transport.insert(notice, intoInboxOf: phone.id)
        _ = try await reopened.poll()
        await XCTAssertTrueAsync(try await reopened.pairedDevices().isEmpty)
    }
}
