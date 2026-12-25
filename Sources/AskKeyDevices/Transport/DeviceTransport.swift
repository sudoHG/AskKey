import Foundation

/// Carries envelopes between devices' inboxes. The CloudKit transport
/// (#285) implements it over the account's private database; tests use the
/// in-memory transport in `AskKeyDevicesTestSupport`. Nothing a transport
/// returns is trusted until the recipient has verified it.
public protocol DeviceTransport: Sendable {
    /// Writes the envelope into the inbox of `envelope.recipient`. A missing
    /// inbox is reported as `DeviceTransportError.recipientUnreachable`; a
    /// failed send is never retried without the caller.
    func send(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws

    /// `send`, also saying whether this call created the record: false when an earlier save of the same
    /// message ID already had, which still counts as delivered. A transport that cannot tell answers true.
    func sendCreatingRecord(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws -> Bool

    /// The changes in `device`'s own inbox since `token`, or all of it when
    /// `token` is nil. An expired token throws
    /// `DeviceTransportError.changeTokenExpired`.
    func fetchInboxChanges(of device: DeviceID, since token: InboxChangeToken?, permit: DeviceSendPermit) async throws -> InboxChanges

    /// Deletes processed or refused messages from `device`'s own inbox.
    func deleteMessages(_ recordNames: [String], from device: DeviceID, permit: DeviceSendPermit) async throws
}

public extension DeviceTransport {
    func sendCreatingRecord(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws -> Bool {
        try await send(envelope, permit: permit)
        return true
    }
}

/// Authority for a single unit of work, including its retries and result.
public final class DeviceSendPermit: @unchecked Sendable {
    let access: DeviceUpgradeAccess
    let epoch: UInt64
    private let pairing: PairingID?
    private let afterRemoval: Bool
    let retiredDevice: DeviceID?
    private let verifyStorage: @Sendable () throws -> Bool
    private var valid = true
    private var enteredSubmission = false
    public var mayHaveSubmitted: Bool { access.serialized { enteredSubmission } }

    init(access: DeviceUpgradeAccess, epoch: UInt64, pairing: PairingID? = nil, retiredDevice: DeviceID? = nil, afterRemoval: Bool = false,
         verifyStorage: @escaping @Sendable () throws -> Bool = { true }) {
        self.access = access
        self.epoch = epoch
        self.afterRemoval = afterRemoval
        self.pairing = pairing
        self.retiredDevice = retiredDevice
        self.verifyStorage = verifyStorage
    }

    /// A late authentication error must not invalidate a recovered account.
    public func invalidateFailingAccount() -> Bool {
        access.serialized {
            guard (try? access.token()) == epoch else { return false }
            access.invalidateAccount(.authenticationFailure)
            return true
        }
    }

    /// Nothing that waits with this permit is handed over any more.
    public func invalidate() { access.serialized { valid = false } }
    public func belongs(to gate: DeviceUpgradeAccess) -> Bool { access === gate }
    public var isValid: Bool { (try? checked { true }) == true }

    public func checked<T>(_ body: () throws -> T) throws -> T {
        try access.checked(epoch) {
            guard retiredDevice == nil, valid, (pairing.map(access.isRevoked) ?? false) == afterRemoval else { throw DeviceMessageRefusal.bindingMismatch }
            guard try verifyStorage() else { throw DeviceMessageRefusal.bindingMismatch }
            return try body()
        }
    }

    /// Only the terminal notices for a removal may use its revoked pairing.
    /// They still belong to the account and storage epoch that began the work.
    public func removalNotice(for id: PairingID) throws -> DeviceSendPermit {
        try removalNotice(for: id) { true }
    }

    /// A kept unpair notice also holds only while the list still keeps it, checked under the gate lock.
    func removalNotice(for id: PairingID, stillOwed: @escaping @Sendable () throws -> Bool) throws -> DeviceSendPermit {
        let notice = DeviceSendPermit(access: access, epoch: epoch, pairing: id, afterRemoval: true, verifyStorage: stillOwed)
        try notice.checked {}
        return notice
    }

    func checkedRemoval<T>(of device: DeviceID, _ body: () throws -> T) throws -> T {
        try access.serialized {
            guard valid, retiredDevice == device, access.generation == epoch, try verifyStorage() else { throw CancellationError() }
            return try body()
        }
    }

    // Called under this permit's lock, immediately before handing off the operation.
    func noteSubmission() { enteredSubmission = true }

    public static func submit<T>(with permit: DeviceSendPermit, _ body: () throws -> T) throws -> T {
        try permit.checked {
            permit.noteSubmission()
            return try body()
        }
    }
}

public protocol DeviceInboxRemoval: Sendable {
    /// Stop admitting work for this identity without waiting for the network.
    func retireInbox()
    func removeInbox(permit: DeviceSendPermit) async throws
}

public extension DeviceInboxRemoval {
    /// Bound the caller's wait even when the transport does not cooperate with cancellation.
    func removeInboxBestEffort(timeout: Duration = .seconds(10), authorize: @escaping @Sendable () async -> DeviceSendPermit?) async {
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let removal = Task {
            if let permit = await authorize(), !Task.isCancelled {
                try? await removeInbox(permit: permit)
            }
            signal.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            signal.finish()
        }
        for await _ in completion {}
        timer.cancel()
        removal.cancel()
    }
}

/// An opaque position in an inbox's change history. The caller keeps it, per
/// storage namespace and per iCloud account.
public struct InboxChangeToken: Hashable, Sendable {
    public let data: Data

    public init(data: Data) {
        self.data = data
    }
}

public struct InboxChanges: Sendable {
    /// Messages added or changed since the token.
    public var envelopes: [DeviceEnvelope]
    /// Records whose fields do not form an envelope (the schema is broken);
    /// they are refused and deleted.
    public var malformedRecordNames: [String]
    /// Records that failed to fetch; the token stays behind them so the next
    /// poll fetches them again, and they are not deleted.
    public var failedRecordNames: [String]
    public var newToken: InboxChangeToken
    /// More changes follow; fetch again from `newToken`.
    public var moreComing: Bool

    public init(envelopes: [DeviceEnvelope], malformedRecordNames: [String] = [], failedRecordNames: [String] = [],
                newToken: InboxChangeToken, moreComing: Bool = false) {
        self.envelopes = envelopes
        self.malformedRecordNames = malformedRecordNames
        self.failedRecordNames = failedRecordNames
        self.newToken = newToken
        self.moreComing = moreComing
    }
}

public enum DeviceTransportError: Error, Equatable, Sendable {
    /// The change token expired; fetch the whole inbox again from no token.
    case changeTokenExpired
    /// The recipient's inbox does not exist.
    case recipientUnreachable
    case networkUnavailable
    /// The connection dropped during the request, or the server's response
    /// was lost; the same request often succeeds at once on a new connection.
    case connectionLost
    case rateLimited(retryAfter: TimeInterval?)
    case quotaExceeded
    case notAuthenticated
    case serviceUnavailable
}

/// Device traffic closed before an inbox fetch reached the service, for example while the
/// transport was still preparing the inbox. Nothing was fetched; the messenger reports a skipped poll.
public struct DeviceTrafficClosedBeforeFetch: Error, Equatable, Sendable {
    public init() {}

    /// The refusal a closed gate gives a permit, or an authentication failure that closed the gate,
    /// as this error; any other error unchanged. Authentication recovery runs from the gate's failure
    /// report, which is made here too, so the caller needs only to learn that the fetch never ran.
    public static func refining(_ error: Error, permit: DeviceSendPermit) -> Error {
        switch error {
        case DeviceMessageRefusal.bindingMismatch: break
        case DeviceTransportError.notAuthenticated: permit.access.reportAuthenticationFailure(in: permit.epoch)
        default: return error
        }
        guard (try? permit.access.token()) == nil else { return error }
        return DeviceTrafficClosedBeforeFetch()
    }
}

/// Every time-dependent path takes an injected clock.
public protocol DeviceClock: Sendable {
    func now() -> Date
    func sleep(for interval: TimeInterval) async throws
    /// Passive local deadlines, independent of network retry sleeps.
    func sleep(until deadline: Date) async throws
}

public extension DeviceClock {
    func sleep(until deadline: Date) async throws {
        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSince(now()))))
    }

    func sleep(for interval: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(interval))
    }
}

public struct SystemDeviceClock: DeviceClock {
    public init() {}

    public func now() -> Date { Date() }
}
