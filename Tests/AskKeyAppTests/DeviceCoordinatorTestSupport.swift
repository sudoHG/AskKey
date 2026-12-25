import AskKeyBroker
import CryptoKit
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import Foundation
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The Mac's coordinator on a real temporary library, with software keys,
/// the in-memory transport, a manual clock and a simulated iPhone. Polling
/// runs only when a test asks for it.
@MainActor
final class DeviceCoordinatorHarness {
    let library: AgentAccessPolicyTestLibrary
    let clock = ManualDeviceClock(Date())
    let transport = InMemoryDeviceTransport()
    let backend: FakeDeviceServicesBackend
    let script = DeviceTestScript()
    let phone: SimulatedPairingPhone
    private(set) var coordinator: DeviceCoordinator

    let automaticPolling: Bool

    init(automaticPolling: Bool = false) throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        self.automaticPolling = automaticPolling
        let clock = self.clock
        // The Broker shares the manual clock, so request deadlines and expiry follow it.
        library = try AgentAccessPolicyTestLibrary(approvalRequests: BrokerApprovalStateMachine(clock: { clock.now() }))
        try library.vault.beginManagementSession(using: .allow)
        backend = FakeDeviceServicesBackend(transport: transport, clock: clock)
        phone = try SimulatedPairingPhone(transport: transport, clock: clock)
        coordinator = Self.makeCoordinator(vault: library.vault, backend: backend, script: script,
                                           automaticPolling: automaticPolling)
    }

    func close() throws {
        coordinator.stop()
        try library.close()
    }

    /// The same keychain, library and inbox state in a new App process.
    func relaunch() async {
        coordinator.stop()
        coordinator = Self.makeCoordinator(vault: library.vault, backend: backend, script: script,
                                           automaticPolling: automaticPolling)
        await coordinator.launch()
    }

    static func makeCoordinator(vault: Vault, backend: FakeDeviceServicesBackend,
                                script: DeviceTestScript, automaticPolling: Bool) -> DeviceCoordinator {
        var environment = DeviceCoordinatorEnvironment(
            vault: vault,
            backend: backend,
            inboxState: VaultDeviceInboxStateStore(vault: vault),
            authenticate: { reason, arguments in
                guard ManagementAuthenticationSubprocess.accepts(reasonKey: reason, argumentCount: arguments.count)
                else { return .failed }
                return await script.authenticate(reason)
            },
            isManagementSessionActive: { script.managementActive },
            displayName: { "Synthetic Mac" },
            log: { script.record($0) },
            automaticPolling: automaticPolling,
            sleep: { seconds in if automaticPolling { try await script.pollSleep.wait(seconds) } },
            deliveryCheckWait: { try await script.deliveryCheckWait.wait($0) },
            isScreenUnlocked: { script.screenUnlocked },
            registerForRemoteNotifications: { script.pushRegistrations += 1 },
            unregisterForRemoteNotifications: { script.pushUnregistrations += 1 },
            processActivity: DeviceProcessActivity(
                begin: {
                    script.activityBegins += 1
                    return NSObject()
                },
                end: { _ in script.activityEnds += 1 }
            ),
            accountRetryWait: { try await script.accountRetry.wait($0) },
            networkPathBecameSatisfied: { script.network.changes() }
        )
        environment.recoveryKeyWindow = .init(authenticate: environment.authenticate, noteActivity: { script.activityNotes += 1 },
                                              copy: { script.copiedKeys.append($0) })
        return DeviceCoordinator(environment: environment)
    }

    var macDeviceID: DeviceID? { coordinator.services?.deviceID }

    /// A Mac and the simulated iPhone as an earlier build left them: the Mac's
    /// three P-256 key items and a v1 list with the flagged iPhone, and the
    /// iPhone's legacy entry for the Mac. The next launch migrates the Mac.
    @discardableResult
    func seedLegacyPairing(_ pair: PairingID) throws -> SoftwareDeviceIdentity {
        let mac = SoftwareDeviceIdentity()
        let key = try SymmetricKey(data: library.keys.loadAppKey())
        let blobs = try mac.storedBlobs(platform: .macOS)
        let handles: [(DeviceKeychainAccount, Data)] = [(.messageKey, blobs.message), (.agreementKey, blobs.agreement),
                                                        (.approvalKey, blobs.approval)]
        for (account, handle) in handles {
            library.keys.deviceItems[account] = DeviceKeyBlobAuthentication.seal(handle, account: account, using: key)
        }
        func oldPeer(_ identity: SoftwareDeviceIdentity, _ platform: DevicePlatform, name: String) throws -> PairedDevice {
            let old = try DeviceCard(bytes: identity.legacyCardBytes(platform: platform, at: 1800000000), legacy: true)
            var entry = PairedDevice(card: old, pairingID: pair, displayName: name, pairedAt: clock.now())
            entry.isApprover = true
            return entry
        }
        let phones = try PairedDeviceList(devices: [oldPeer(phone.identity, .iOS, name: "Pocket phone")])
        library.keys.deviceItems[.pairedDevices] = try PairedDeviceListAuthentication.seal(phones, using: key)
        let cache = library.vault.libraryDirectory.appendingPathComponent("device-inbox.json")
        try Data(#"{"listAccount":"_synthetic-account-1"}"#.utf8).write(to: cache)
        try phone.store.savePairedDeviceList(PairedDeviceList(devices: [oldPeer(mac, .macOS, name: "Studio Mac")]))
        return mac
    }

    /// Starts pairing and has the iPhone scan the QR code; the Mac then
    /// freezes the request and sends its challenge.
    func startAndScan() async throws -> PairingPeer {
        await coordinator.startPairing()
        guard case .showingQRCode(let text, _) = coordinator.pairing else {
            XCTFail("the Mac shows the QR code, not \(String(describing: coordinator.pairing))")
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        try await phone.scan(text)
        await coordinator.refresh()
        guard case .waitingForIPhone(let peer, _) = coordinator.pairing else {
            XCTFail("the Mac waits for the iPhone, not \(String(describing: coordinator.pairing))")
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        return peer
    }

    /// Runs the pairing up to the code entry and returns the iPhone's code.
    func reachCodeEntry() async throws -> String {
        _ = try await startAndScan()
        try await phone.poll()
        await coordinator.refresh()
        guard case .enteringCode = coordinator.pairing, let code = await phone.shownCode() else {
            XCTFail("the Mac asks for the code the iPhone shows, not \(String(describing: coordinator.pairing))")
            throw DeviceMessengerError.notAwaitingConfirmation
        }
        return code
    }

    /// A complete pairing with the simulated iPhone, its delivery check answered.
    func pairPhone() async throws {
        try await pairPhoneLeavingSheetOpen()
        await coordinator.cancelPairing()
        try await phone.poll()
        await coordinator.refresh()
    }

    /// A complete pairing; the sheet stays open on the paired state.
    func pairPhoneLeavingSheetOpen() async throws {
        let code = try await reachCodeEntry()
        await coordinator.enterPairingCode(code)
        await coordinator.confirmPairing()
        try await phone.confirm()
        try await phone.poll()
        await coordinator.refresh()
        guard case .paired = coordinator.pairing else {
            XCTFail("the Mac paired, not \(String(describing: coordinator.pairing))")
            throw DeviceMessengerError.notAwaitingConfirmation
        }
    }

    /// Every confirmation the Mac sent.
    func macConfirmations() -> [DeviceEnvelope] {
        guard let mac = macDeviceID else { return [] }
        return transport.sentEnvelopes.filter { $0.kind == Int64(MessageKind.pairingConfirmation.rawValue) && $0.sender == mac.text }
    }

    func macSent(_ kind: MessageKind) -> [DeviceEnvelope] {
        guard let mac = macDeviceID else { return [] }
        return transport.sentEnvelopes.filter { $0.kind == Int64(kind.rawValue) && $0.sender == mac.text }
    }

    /// What the coordinator publishes, for checks that nothing shows the code.
    func publishedState() -> String {
        [String(reflecting: coordinator.pairing), String(reflecting: coordinator.pairingFeedback),
         String(reflecting: coordinator.devices), String(reflecting: coordinator.availability)].joined(separator: "\n")
    }

    /// Waits, for at most five seconds, until work on other executors made
    /// `condition` true.
    func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Opens a message addressed to `identity`, as that device would.
    static func open(_ envelope: DeviceEnvelope, by identity: SoftwareDeviceIdentity, qr: PairingQRPayload, now: Date) throws -> InnerMessage {
        let ownID = DeviceID(messagePublicKey: identity.messagePublicKey)
        let routing = try MessageCodec.routing(of: envelope, ownID: ownID, now: now)
        return try MessageCodec.open(envelope, routing: routing, ownID: ownID, identity: identity, scope: qr.sessionID.rawValue,
                                     preSharedKey: qr.preSharedKey, now: now)
    }
}

extension XCTestCase {
    /// Makes `coordinator` the App's own until the test ends. Then the one before it is back, or none.
    @MainActor
    func installHost(_ coordinator: DeviceCoordinator) {
        let previous = DeviceServicesHost.coordinator
        DeviceServicesHost.install(coordinator)
        addTeardownBlock { @MainActor in DeviceServicesHost.install(previous) }
    }
}

/// What the person and the system do while a test runs.
@MainActor
final class DeviceTestScript {
    var managementActive = true
    /// Whether the Mac's screen is unlocked; locked by default.
    var screenUnlocked = false
    var pushRegistrations = 0
    var pushUnregistrations = 0
    var activityBegins = 0
    var activityEnds = 0
    var activityHeld: Bool { activityBegins > activityEnds }
    /// The waits of the account re-check's backoff, which pass only when the test says so.
    let accountRetry = ManualAccountRetryWait()
    let deliveryCheckWait = ManualAccountRetryWait()
    /// The automatic polling schedules' waits, when a harness runs them.
    let pollSleep = ManualAccountRetryWait()
    /// The network path, which becomes satisfied only when the test says so.
    let network = FakeNetworkPath()
    /// Each prompt's answer, in order; afterwards every prompt succeeds.
    var authenticationResults: [ManagementAuthenticationResult] = []
    var duringAuthentication: (@MainActor () async -> Void)?
    private(set) var authenticationReasons: [String] = []
    /// How often a recovery key's sheet has kept the management session open, and what it has copied.
    var activityNotes = 0
    var copiedKeys: [String] = []
    private let events = DeviceEventLog()

    func authenticate(_ reason: String) async -> ManagementAuthenticationResult {
        authenticationReasons.append(reason)
        await duringAuthentication?()
        return authenticationResults.isEmpty ? .authenticated(.allow) : authenticationResults.removeFirst()
    }

    nonisolated func record(_ event: DeviceServicesEvent) { events.append(event) }

    var loggedEvents: [DeviceServicesEvent] { events.all }
}

final class DeviceEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [DeviceServicesEvent] = []

    func append(_ event: DeviceServicesEvent) { lock.withLock { events.append(event) } }
    var all: [DeviceServicesEvent] { lock.withLock { events } }
}

/// The account re-check's waits (#376). Each one passes only when a test
/// calls `pass()`; a cancelled one throws.
@MainActor
final class ManualAccountRetryWait {
    /// Each wait a test let pass, in seconds, in order.
    private(set) var elapsed: [TimeInterval] = []
    private var waiters: [UUID: (seconds: TimeInterval, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var passes = 0

    var isWaiting: Bool { !waiters.isEmpty }

    func wait(_ seconds: TimeInterval) async throws {
        if passes > 0 {
            passes -= 1
            elapsed.append(seconds)
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await suspend(id, seconds: seconds)
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func suspend(_ id: UUID, seconds: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                waiters[id] = (seconds, continuation)
            }
        }
    }

    /// Lets the wait that is out pass, or else the next one.
    func pass() {
        guard let (id, waiter) = waiters.first else {
            passes += 1
            return
        }
        waiters[id] = nil
        elapsed.append(waiter.seconds)
        waiter.continuation.resume()
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}

/// The network path as a test plays it: each monitor the coordinator starts
/// is a stream that yields when the test says the path became satisfied.
final class FakeNetworkPath: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var starts = 0

    /// How many monitors were started.
    var started: Int { lock.withLock { starts } }
    /// How many monitors are running.
    var running: Int { lock.withLock { continuations.count } }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
        }
        lock.withLock {
            starts += 1
            continuations[id] = continuation
        }
        return stream
    }

    func becomeSatisfied() {
        for continuation in lock.withLock({ Array(continuations.values) }) { continuation.yield() }
    }
}
