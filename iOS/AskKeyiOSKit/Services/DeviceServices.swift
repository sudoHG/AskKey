import AskKeyDevices
import Foundation

/// Passes every call to the transport and remembers the plaintext kind of
/// each fetched record, so the app can tell which processed messages were
/// delivery checks. A processed message's plaintext kind equals its signed
/// kind; the messenger refuses any other. It fetches records by name when
/// the transport can (ADR 0014 → Polling the known records).
final class KindRecordingTransport: InboxTransport, NamedInboxFetching, @unchecked Sendable {
    let base: any InboxTransport
    private let lock = NSLock()
    private var kinds: [String: Int64] = [:]
    private var watched: [String: Int64?] = [:]

    init(base: any InboxTransport) {
        self.base = base
    }

    /// The kinds recorded since the last call.
    func takeKinds() -> [String: Int64] {
        lock.withLock {
            defer { kinds = [:] }
            return kinds
        }
    }

    /// Also keeps the kind of `recordName` apart until `takeWatchedKind`,
    /// so a poll running alongside cannot take it.
    func watchKind(of recordName: String) {
        lock.withLock { watched[recordName] = .some(nil) }
    }

    /// The kind recorded for a watched record since `watchKind`; stops watching it.
    func takeWatchedKind(of recordName: String) -> Int64? {
        lock.withLock { watched.removeValue(forKey: recordName) ?? nil }
    }

    private func record(_ envelopes: [DeviceEnvelope]) {
        lock.withLock {
            for envelope in envelopes {
                kinds[envelope.recordName] = envelope.kind
                if watched[envelope.recordName] != nil { watched[envelope.recordName] = envelope.kind }
            }
        }
    }

    func send(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws {
        try await base.send(envelope, permit: permit)
    }

    func sendCreatingRecord(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws -> Bool {
        try await base.sendCreatingRecord(envelope, permit: permit)
    }

    func fetchInboxChanges(of device: DeviceID, since token: InboxChangeToken?, permit: DeviceSendPermit) async throws -> InboxChanges {
        let changes = try await base.fetchInboxChanges(of: device, since: token, permit: permit)
        record(changes.envelopes)
        return changes
    }

    func deleteMessages(_ recordNames: [String], from device: DeviceID, permit: DeviceSendPermit) async throws {
        try await base.deleteMessages(recordNames, from: device, permit: permit)
    }

    /// Throws `DeviceMessengerError.namedFetchUnavailable` when the
    /// transport cannot fetch by name.
    func fetchMessages(named recordNames: [String], from device: DeviceID, permit: DeviceSendPermit) async throws -> NamedInboxFetch {
        guard let fetcher = base as? any NamedInboxFetching else { throw DeviceMessengerError.namedFetchUnavailable }
        let fetch = try await fetcher.fetchMessages(named: recordNames, from: device, permit: permit)
        record(fetch.envelopes)
        return fetch
    }

    func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState {
        await base.accountState(storedUserRecordName: storedUserRecordName, onAuthenticationFailure: onAuthenticationFailure)
    }

    func prepareInbox(permit: DeviceSendPermit) async throws -> InboxPreparation {
        try await base.prepareInbox(permit: permit)
    }

    func retireInbox() {
        base.retireInbox()
    }

    func removeInbox(permit: DeviceSendPermit) async throws {
        try await base.removeInbox(permit: permit)
    }
}

/// One identity's running services: the messenger over the transport and
/// the keychain list. The app drops it before deleting anything, so no
/// work that started earlier can write afterwards.
final class DeviceServices {
    let identity: any DeviceIdentity
    let deviceID: DeviceID
    let transport: KindRecordingTransport
    let registry: PairedDeviceRegistry
    let listStore: PairedDeviceListKeychainStore
    private(set) var messenger: DeviceMessenger
    /// Grows whenever the messenger is replaced; a handler call carries the
    /// generation of the messenger that made it.
    private(set) var generation = 0
    private let clock: any DeviceClock
    private let approvalHandler: Handler?
    private let removalHook: PairedDeviceRemovalHook?

    typealias Handler = @Sendable (VerifiedApprovalMessage, DeviceSendPermit, _ generation: Int) async -> ApprovalMessageHandling

    /// `approvalHandler` receives verified approval messages (kinds 10–13)
    /// with the messenger's generation. The removal hook cleans up a revoked Mac.
    init(identity: any DeviceIdentity, transport: any InboxTransport, listStore: PairedDeviceListKeychainStore,
         clock: any DeviceClock, inboxToken: InboxChangeToken?, approvalHandler: Handler? = nil,
         removalHook: PairedDeviceRemovalHook? = nil) {
        self.identity = identity
        self.clock = clock
        self.approvalHandler = approvalHandler
        self.removalHook = removalHook
        deviceID = DeviceID(messagePublicKey: identity.messagePublicKey)
        self.transport = KindRecordingTransport(base: transport)
        self.listStore = listStore
        registry = PairedDeviceRegistry(store: listStore)
        messenger = DeviceMessenger(identity: identity, platform: .iOS, registry: registry,
                                    transport: self.transport, clock: clock, upgradeAccess: listStore.access, inboxToken: inboxToken,
                                    approvalHandler: Self.bind(approvalHandler, to: 0), removalHook: removalHook)
    }

    /// After an account change: the old account's token and in-memory
    /// session ends; its account-bound undo window and the list survive. Calls from the old
    /// messenger, which may still be fetching, carry the old generation.
    func restartMessenger() {
        generation += 1
        messenger = DeviceMessenger(identity: identity, platform: .iOS, registry: registry, transport: transport,
                                    clock: clock, upgradeAccess: listStore.access, inboxToken: nil, approvalHandler: Self.bind(approvalHandler, to: generation),
                                    removalHook: removalHook, retainingUndoFrom: messenger)
    }

    private static func bind(_ handler: Handler?, to generation: Int) -> ApprovalMessageHandler? {
        guard let handler else { return nil }
        return { message, permit in await handler(message, permit, generation) }
    }

    /// Seals approval messages with this identity and clock.
    var sealer: DeviceMessageSealer { DeviceMessageSealer(identity: identity, clock: clock) }
}
