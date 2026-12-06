@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// Simulated devices in one process: software keys, one in-memory transport
/// standing in for the account's private database, and one manual clock.
final class DeviceHarness {
    var qr: PairingQRPayload?
    let clock = ManualDeviceClock()
    let transport = InMemoryDeviceTransport()
    /// Builds each messenger's transport; nil gives every device the shared
    /// in-memory transport.
    var makeTransport: ((DeviceID, DevicePlatform) -> any DeviceTransport)?

    func transport(for device: DeviceID, platform: DevicePlatform) -> any DeviceTransport {
        makeTransport?(device, platform) ?? transport
    }

    func makeDevice(_ platform: DevicePlatform, list: PairedDeviceList = PairedDeviceList(),
                    identity: SoftwareDeviceIdentity = SoftwareDeviceIdentity(), clockOffset: TimeInterval = 0,
                    approvalHandler: ApprovalMessageHandler? = nil,
                    removalHook: PairedDeviceRemovalHook? = nil) throws -> SimulatedDevice {
        let store = InMemoryPairedDeviceListStore(list)
        return try SimulatedDevice(identity: identity, store: store, platform: platform, harness: self,
                               options: .init(clockOffset: clockOffset, approvalHandler: approvalHandler,
                                              removalHook: removalHook))
    }

    /// Runs every pairing step: the person types the phone's code on the
    /// Mac and confirms on both devices. Returns the code the phone showed.
    @discardableResult
    func pair(_ mac: SimulatedDevice, _ phone: SimulatedDevice, file: StaticString = #filePath,
              line: UInt = #line) async throws -> PairingCode {
        let qr = try await mac.startPairing(displayName: "Studio Mac")
        try await phone.messenger.joinPairing(scannedText: qr.text, displayName: "Pocket Phone")
        _ = try await mac.messenger.poll()
        _ = try await phone.messenger.poll()
        _ = try await mac.messenger.poll()
        let macPhase = await mac.phase()
        guard case .enteringCode = macPhase else {
            XCTFail("the Mac asks for the code, not \(String(describing: macPhase))", file: file, line: line)
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        let shownOnPhone = await phone.code()
        let phoneCode = try XCTUnwrap(shownOnPhone, "the phone shows a code", file: file, line: line)
        try await mac.messenger.enterPairingCode(phoneCode.formatted)
        try await mac.messenger.confirmPairing(approvalReason: "Pair with the phone")
        try await phone.messenger.confirmPairing(approvalReason: "Pair with the Mac")
        _ = try await mac.messenger.poll()
        _ = try await phone.messenger.poll()
        return phoneCode
    }
}

final class SimulatedDevice {
    /// The device's own clock offset from the harness clock, and its hooks.
    struct Options {
        var clockOffset: TimeInterval = 0
        var approvalHandler: ApprovalMessageHandler?
        var removalHook: PairedDeviceRemovalHook?
    }

    let identity: SoftwareDeviceIdentity
    let store: InMemoryPairedDeviceListStore
    let platform: DevicePlatform
    let clock: any DeviceClock
    private let registryStore: any PairedDeviceListStore
    private let options: Options
    private(set) var messenger: DeviceMessenger
    private unowned let harness: DeviceHarness

    /// `registryStore` replaces `store` behind the messenger when given.
    init(identity: SoftwareDeviceIdentity, store: InMemoryPairedDeviceListStore, platform: DevicePlatform,
         harness: DeviceHarness, registryStore: (any PairedDeviceListStore)? = nil, options: Options = Options()) throws {
        self.identity = identity
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        try identity.freeze(platform: platform, date: harness.clock.now())
        store.owner = identity.frozenCard
        self.store = store
        self.platform = platform
        self.harness = harness
        self.registryStore = registryStore ?? store
        self.options = options
        clock = options.clockOffset == 0 ? harness.clock : OffsetDeviceClock(base: harness.clock, offset: options.clockOffset)
        messenger = Self.messenger(identity, self.registryStore, platform, harness, clock, options)
    }

    func startPairing(displayName: String) async throws -> PairingQRPayload {
        let qr = try await messenger.startPairing(displayName: displayName)
        harness.qr = qr
        return qr
    }

    var pairingSalt: HPKEPreSharedKey? { harness.qr?.preSharedKey }
    var card: DeviceCard { identity.frozenCard! }
    var id: DeviceID { messenger.deviceID }

    /// The same keys and stored list in a new process: sessions, processed
    /// message IDs and pending checks are gone.
    func restart() {
        messenger = Self.messenger(identity, registryStore, platform, harness, clock, options)
    }

    func devices() async throws -> [PairedDevice] {
        try await messenger.pairedDevices()
    }

    func entry(for other: SimulatedDevice) async throws -> PairedDevice? {
        try await devices().first { $0.deviceID == other.id }
    }

    func phase() async -> PairingPhase? {
        await messenger.pairingPhase
    }

    /// The code this device shows; only a responder shows one.
    func code() async -> PairingCode? {
        if case .showingCode(let code, _, _) = await phase() { return code }
        return nil
    }

    /// The code this device derived, read from inside the module. Tests use
    /// it where the person would read the code off the other device before
    /// the test delivered it there.
    func derivedCode() async -> PairingCode? {
        await messenger.testingSessionCode()
    }

    /// Confirms as the person would: an initiator first enters `code` (by
    /// default the code it derived) unless one was accepted; a responder
    /// confirms without typing.
    func confirm(typing code: PairingCode? = nil) async throws {
        if await messenger.testingSessionRole() == .initiator, await !messenger.testingCodeAccepted() {
            var typed = code
            if typed == nil { typed = await derivedCode() }
            try await messenger.enterPairingCode(typed?.formatted ?? "000000")
        }
        try await messenger.confirmPairing(approvalReason: "Pair")
    }

    /// The initiator's frozen responder, once it sent its challenge.
    func frozenPeer() async -> PairingPeer? {
        switch await phase() {
        case .waitingForResponder(let peer), .enteringCode(let peer, _), .codeAccepted(let peer), .waitingForPeer(let peer):
            return peer
        default:
            return nil
        }
    }

    func pairingID() async -> PairingID? {
        if case .paired(_, let pairingID) = await phase() { return pairingID }
        return nil
    }

    @discardableResult
    func poll() async throws -> InboxReport {
        try await pass().inbox
    }

    /// One inbox pass as both apps run it: the poll, then the kept unpair notices.
    @discardableResult
    func pass() async throws -> (inbox: InboxReport, notices: UnpairNoticeReport) {
        let report = try await messenger.poll()
        let notices = await messenger.sendOwedUnpairNotices()
        // Protocol step tests deliver all scheduled saves, and any step queued behind one,
        // before stepping the other device.
        _ = await messenger.settleUpgradeSends(until: .distantFuture)
        return (report, notices)
    }

    private static func messenger(_ identity: SoftwareDeviceIdentity, _ store: any PairedDeviceListStore,
                                  _ platform: DevicePlatform, _ harness: DeviceHarness, _ clock: any DeviceClock,
                                  _ options: Options) -> DeviceMessenger {
        DeviceMessenger(identity: identity, platform: platform, registry: PairedDeviceRegistry(store: store),
                        transport: harness.transport(for: identity.deviceID, platform: platform), clock: clock, upgradeAccess: .init(enabled: true),
                        approvalHandler: options.approvalHandler, removalHook: options.removalHook)
    }
}

/// A device clock that runs a fixed offset ahead of (or behind) another.
final class OffsetDeviceClock: DeviceClock, @unchecked Sendable {
    let base: any DeviceClock
    let offset: TimeInterval

    init(base: any DeviceClock, offset: TimeInterval) {
        self.base = base
        self.offset = offset
    }

    func sleep(for interval: TimeInterval) async throws { try await base.sleep(for: interval) }

    func now() -> Date { base.now().addingTimeInterval(offset) }
}

extension DeviceMessenger {
    func testingSessionCode() -> PairingCode? { session?.code }
    func testingSessionRole() -> PairingRole? { session?.role }
    func testingCodeAccepted() -> Bool { session?.codeAccepted == true }
    func testingQueue(_ envelope: DeviceEnvelope) { session?.outbox.append(envelope) }
}

extension PairingPhase {
    var endReason: PairingEndReason? {
        if case .ended(let reason) = self { return reason }
        return nil
    }
}

extension InMemoryDeviceTransport {
    /// Delivers everything except envelopes of the given kind.
    func dropping(_ kind: MessageKind, from sender: DeviceID? = nil) {
        interceptor = { envelope in
            envelope.kind == Int64(kind.rawValue) && (sender == nil || envelope.sender == sender?.text) ? .drop : .deliver
        }
    }

    func delaying(_ kind: MessageKind, from sender: DeviceID? = nil) {
        interceptor = { envelope in
            envelope.kind == Int64(kind.rawValue) && (sender == nil || envelope.sender == sender?.text) ? .delay : .deliver
        }
    }

    func lastSent(_ kind: MessageKind, from sender: DeviceID) -> DeviceEnvelope? {
        sentEnvelopes.last { $0.kind == Int64(kind.rawValue) && $0.sender == sender.text }
    }
}

// XCTest's assertions take synchronous autoclosures; these take async ones.

func XCTAssertEqualAsync<T: Equatable>(_ expression1: @autoclosure () async throws -> T,
                                       _ expression2: @autoclosure () async throws -> T,
                                       _ message: @autoclosure () -> String = "",
                                       file: StaticString = #filePath, line: UInt = #line) async {
    do {
        let first = try await expression1()
        let second = try await expression2()
        XCTAssertEqual(first, second, message(), file: file, line: line)
    } catch {
        XCTFail("threw \(error) \(message())", file: file, line: line)
    }
}

func XCTAssertNotEqualAsync<T: Equatable>(_ expression1: @autoclosure () async throws -> T,
                                          _ expression2: @autoclosure () async throws -> T,
                                          _ message: @autoclosure () -> String = "",
                                          file: StaticString = #filePath, line: UInt = #line) async {
    do {
        let first = try await expression1()
        let second = try await expression2()
        XCTAssertNotEqual(first, second, message(), file: file, line: line)
    } catch {
        XCTFail("threw \(error) \(message())", file: file, line: line)
    }
}

func XCTAssertTrueAsync(_ expression: @autoclosure () async throws -> Bool, _ message: @autoclosure () -> String = "",
                        file: StaticString = #filePath, line: UInt = #line) async {
    await XCTAssertEqualAsync(try await expression(), true, message(), file: file, line: line)
}

func XCTAssertFalseAsync(_ expression: @autoclosure () async throws -> Bool, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) async {
    await XCTAssertEqualAsync(try await expression(), false, message(), file: file, line: line)
}

func XCTAssertNilAsync<T>(_ expression: @autoclosure () async throws -> T?, _ message: @autoclosure () -> String = "",
                          file: StaticString = #filePath, line: UInt = #line) async {
    do {
        let value = try await expression()
        XCTAssertNil(value, message(), file: file, line: line)
    } catch {
        XCTFail("threw \(error) \(message())", file: file, line: line)
    }
}

func XCTAssertNotNilAsync<T>(_ expression: @autoclosure () async throws -> T?, _ message: @autoclosure () -> String = "",
                             file: StaticString = #filePath, line: UInt = #line) async {
    do {
        let value = try await expression()
        XCTAssertNotNil(value, message(), file: file, line: line)
    } catch {
        XCTFail("threw \(error) \(message())", file: file, line: line)
    }
}

func XCTUnwrapAsync<T>(_ expression: @autoclosure () async throws -> T?, _ message: @autoclosure () -> String = "",
                       file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let value = try await expression()
    return try XCTUnwrap(value, message(), file: file, line: line)
}
