import AskKeyDevices
import CloudKit
import Foundation
import os

/// The one record a push names, in this iPhone's own inbox, and sends to a
/// Mac's existing inbox. It has no way to delete a record, and it never
/// creates or repairs a zone.
protocol NotificationInbox: Sendable {
    func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState
    /// Nil when there is no record with that name.
    func fetchMessage(named recordName: String, permit: DeviceSendPermit) async throws -> DeviceEnvelope?
    func send(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws
}

/// The CloudKit inbox of this iPhone.
struct CloudKitNotificationInbox: NotificationInbox {
    /// CloudKit answered for the record itself with an error, not "missing".
    struct RecordFetchFailed: Error {}

    let transport: CloudKitDeviceTransport

    func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState {
        await transport.accountState(storedUserRecordName: storedUserRecordName, onAuthenticationFailure: onAuthenticationFailure)
    }

    func fetchMessage(named recordName: String, permit: DeviceSendPermit) async throws -> DeviceEnvelope? {
        let fetch = try await transport.fetchMessages(named: [recordName], from: transport.deviceID,
                                                      permit: permit, repairMissingZone: false)
        if fetch.failedRecordNames.contains(recordName) { throw RecordFetchFailed() }
        return fetch.envelopes.first { $0.recordName == recordName }
    }

    func send(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws {
        try await transport.send(envelope, permit: permit)
    }
}

/// A push as the extension reads it: only what CloudKit's query
/// notification says, every part of it a routing hint.
struct PushInfo: Equatable, Sendable {
    /// The record the push names, when it is a message ID.
    let recordName: String?
    let subscriptionID: String?
    let zoneName: String?

    init(userInfo: [AnyHashable: Any]) {
        let query = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification
        let name = query?.recordID?.recordName
        recordName = name.flatMap { MessageID(text: $0) == nil ? nil : $0 }
        subscriptionID = query?.subscriptionID
        zoneName = query?.recordID?.zoneID.zoneName
    }
}

/// Why a notification keeps the generic text. None of them sends anything.
enum GenericReason: Equatable, Sendable {
    case notAMessagePush
    /// The keychain cannot be read, for example before the first unlock
    /// since the phone started, or a key no longer works.
    case keysUnavailable
    case noIdentity
    case otherDevice
    case listUnavailable
    /// This build has no CloudKit container.
    case noContainer
    case fetchFailed
    case notFound
    /// The delivery check verified, but its reply could not be sent.
    case replyFailed
    case refused(DeviceMessageRefusal)
    case notARequest
    case notFromMac
    case notApprover
    /// The system's time ran out; whatever is left sends nothing.
    case timedOut
}

/// A detailed notification: the card sentence, a thread per Mac and the
/// interruption level the budget allows.
struct RequestNotification: Equatable, Sendable {
    let body: String
    let threadIdentifier: String
    let isTimeSensitive: Bool
}

enum NotificationDecision: Equatable, Sendable {
    case generic(GenericReason)
    /// Generic text after replying to a verified delivery check.
    case answeredDeliveryCheck
    case request(RequestNotification)
}

/// Everything the processor uses, so tests can stand in for it.
struct NotificationEnvironment: Sendable {
    var keychain: ExtensionKeychain
    /// Restores the identity from its key blobs; restoring reads only the
    /// public keys and uses no key.
    var restoreIdentity: @Sendable (DeviceIdentityKeyBlobs) throws -> any DeviceIdentity
    /// Nil when this build has no CloudKit container.
    var makeInbox: @Sendable (DeviceID) -> (any NotificationInbox)?
    var clock: any DeviceClock
    var strings: NotificationStrings
}

/// One push, from the record it names to the notification (ADR 0014 →
/// Notification Service Extension). It shows details only for an approval
/// request that verifies and comes from a Mac whose entry carries this
/// iPhone's approval flag, and sends only a receipt for such a request or a
/// reply to a verified delivery check, both with the message key. It never
/// deletes a record, writes the paired-device list, uses the approval key
/// or checks replay. Once the task is cancelled it sends nothing more.
struct NotificationProcessor: Sendable {
    let environment: NotificationEnvironment

    func process(_ push: PushInfo) async -> NotificationDecision {
        let access = DeviceUpgradeAccess()
        let decision = await withTaskCancellationHandler {
            await decide(push, access: access)
        } onCancel: {
            access.invalidateAccount()
        }
        NotificationLog.decision(decision, recordName: push.recordName)
        return decision
    }

    private func decide(_ push: PushInfo, access: DeviceUpgradeAccess) async -> NotificationDecision {
        guard let recordName = push.recordName else { return .generic(.notAMessagePush) }
        let identity: any DeviceIdentity
        do {
            guard let blobs = try environment.keychain.identityBlobs() else { return .generic(.noIdentity) }
            identity = try environment.restoreIdentity(blobs)
        } catch {
            return .generic(.keysUnavailable)
        }
        let deviceID = DeviceID(messagePublicKey: identity.messagePublicKey)
        guard CloudKitInboxLayout.isPush(subscriptionID: push.subscriptionID, zoneName: push.zoneName, for: deviceID) else {
            return .generic(.otherDevice)
        }
        guard let inbox = environment.makeInbox(deviceID) else { return .generic(.noContainer) }
        let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
            access.invalidateAccount()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let ticket = access.beginRecheck()
        guard !Task.isCancelled else { return .generic(.timedOut) }
        guard let binding = try? environment.keychain.pairedDeviceList().listAccount,
              await inbox.accountState(storedUserRecordName: binding, onAuthenticationFailure: access.accountProbeFailure(for: ticket)) == .available(userRecordName: binding),
              (try? access.finishRecheck(ticket, account: binding) { try environment.keychain.pairedDeviceList().listAccount == binding }) == true,
              let fetchPermit = try? access.permit()
        else { return .generic(.listUnavailable) }
        let envelope: DeviceEnvelope?
        do {
            envelope = try await inbox.fetchMessage(named: recordName, permit: fetchPermit)
        } catch {
            return .generic(Task.isCancelled ? .timedOut : .fetchFailed)
        }
        guard !Task.isCancelled else { return .generic(.timedOut) }
        guard let envelope, envelope.recordName == recordName else { return .generic(.notFound) }
        // Read after the fetch, so a Mac removed while CloudKit answered is
        // already gone from the list the checks use.
        let list: PairedDeviceList
        do {
            guard await inbox.accountState(storedUserRecordName: binding, onAuthenticationFailure: access.accountProbeFailure(for: ticket)) == .available(userRecordName: binding)
            else { return .generic(.listUnavailable) }
            list = try environment.keychain.pairedDeviceList()
            guard access.finishRecheck(ticket, account: binding, verify: { list.listAccount == binding }) else { return .generic(.listUnavailable) }
        } catch {
            return .generic(.listUnavailable)
        }
        let verdict: DeviceMessageVerdict
        do {
            verdict = try DeviceMessageVerifier(identity: identity, list: list).verify(envelope, now: environment.clock.now())
        } catch {
            return .generic(.keysUnavailable)
        }
        func permit(for sender: PairedDevice) throws -> DeviceSendPermit {
            try access.permit(for: sender.pairingID) {
                try environment.keychain.stillPaired(sender, account: binding)
            }
        }
        let sealer = DeviceMessageSealer(identity: identity, clock: environment.clock)
        switch verdict {
        case .refused(let refusal):
            return .generic(.refused(refusal))
        case .deliveryCheck(let check):
            guard let reply = try? sealer.sealDeliveryCheckReply(answering: check) else { return .generic(.keysUnavailable) }
            guard let authority = try? permit(for: check.sender) else { return .generic(.listUnavailable) }
            switch await send(reply.envelope, to: inbox, permit: authority) {
            case .cancelled: return .generic(.timedOut)
            case .failed: return .generic(.replyFailed)
            case .sent: break
            }
            guard (try? authority.checked({
                NotificationStateStore(keychain: environment.keychain).recordDeliveryCheck(recordName, at: environment.clock.now())
            })) != nil else { return .generic(.listUnavailable) }
            return .answeredDeliveryCheck
        case .approval(let message):
            guard case .request(let request) = message.message else { return .generic(.notARequest) }
            guard message.sender.platform == .macOS else { return .generic(.notFromMac) }
            guard message.sender.activeApprover else { return .generic(.notApprover) }
            let body = NotificationText.requestBody(request, macName: message.sender.displayName,
                                                    strings: environment.strings)
            // The app sends its own receipt when it processes the request,
            // so one that cannot be sealed or sent here changes nothing else.
            guard let authority = try? permit(for: message.sender) else { return .generic(.listUnavailable) }
            if let receipt = try? sealer.sealApprovalReceipt(answering: message),
               await send(receipt.envelope, to: inbox, permit: authority) == .cancelled {
                return .generic(.timedOut)
            }
            guard await inbox.accountState(storedUserRecordName: binding, onAuthenticationFailure: access.accountProbeFailure(for: ticket)) == .available(userRecordName: binding),
                  let current = try? environment.keychain.pairedDeviceList(), current.listAccount == binding,
                  current.device(message.senderID) == message.sender else { return .generic(.listUnavailable) }
            guard !Task.isCancelled else { return .generic(.timedOut) }
            guard let timeSensitive = try? authority.checked({
                NotificationStateStore(keychain: environment.keychain)
                    .claimTimeSensitive(for: message.senderID, at: environment.clock.now())
            }) else { return .generic(.listUnavailable) }
            return .request(RequestNotification(body: body, threadIdentifier: "mac_" + message.senderID.text,
                                                isTimeSensitive: timeSensitive))
        }
    }

    private enum SendOutcome {
        case sent
        case failed
        /// The system's time ran out first; nothing was handed to CloudKit.
        case cancelled
    }

    /// Sends unless the system's time ran out. A send already handed to
    /// CloudKit cannot be taken back. A failed send is logged; the app
    /// replies again when it processes the message.
    private func send(_ envelope: DeviceEnvelope, to inbox: any NotificationInbox, permit: DeviceSendPermit) async -> SendOutcome {
        guard !Task.isCancelled else { return .cancelled }
        do {
            try await inbox.send(envelope, permit: permit)
            return .sent
        } catch {
            if Task.isCancelled { return .cancelled }
            NotificationLog.sendFailed(envelope.recordName, error)
            return .failed
        }
    }
}

/// The unified log, without content: record names and reasons only.
enum NotificationLog {
    private static let logger = Logger(subsystem: "com.sudohg.askkey.ios.notification-service", category: "Notifications")

    static func decision(_ decision: NotificationDecision, recordName: String?) {
        let name = recordName ?? "none"
        switch decision {
        case .generic(let reason):
            logger.notice("Record \(name, privacy: .public): generic text, \(String(describing: reason), privacy: .public)")
        case .answeredDeliveryCheck:
            logger.notice("Record \(name, privacy: .public): answered a delivery check")
        case .request(let notification):
            logger.notice("Record \(name, privacy: .public): request shown, time-sensitive \(notification.isTimeSensitive, privacy: .public)")
        }
    }

    static func sendFailed(_ recordName: String, _ error: Error) {
        let code = (error as? DeviceTransportError).map { String(describing: $0) }
            ?? "\((error as NSError).domain) \((error as NSError).code)"
        logger.error("Sending \(recordName, privacy: .public) failed: \(code, privacy: .public)")
    }
}
