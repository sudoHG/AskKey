import Foundation

/// The CloudKit record type a message is written as. `AlertMessage` may show
/// a notification on an iPhone; `QuietMessage` never does.
public enum MessageRecordType: String, Hashable, Sendable, CaseIterable, Codable {
    case alert = "AlertMessage"
    case quiet = "QuietMessage"
}

/// The message kinds and what ADR 0013 → Sealed messages and ADR 0014 →
/// Encodings fix for each: the record type, the HPKE mode, and the longest
/// allowed lifetime.
public enum MessageKind: UInt8, Hashable, Sendable, CaseIterable {
    case pairingRequest = 1
    case pairingChallenge = 2
    case pairingConfirmation = 3
    case pairingCancellation = 4
    case pairingWithdrawal = 5
    case unpairNotice = 6
    case deliveryCheck = 7
    case deliveryCheckReply = 8
    case pairingReveal = 9
    case approvalRequest = 10
    case approvalDecision = 11
    case approvalClosed = 12
    case approvalReceipt = 13
    // 14 is reserved: it was the approver confirmation, retired by #336
    // (ADR 0014). Like any kind this build does not know, a record of kind
    // 14 is refused as `unknownKind` and an inner message of kind 14 as
    // `malformed`. A later kind takes a new number.

    case cardPublication = 15
    case upgradeOffer = 16
    case upgradeReady = 17
    case upgradeCommit = 18
    case upgradeAcknowledgement = 19

    /// A Mac takes kind 2 only while it is a sync enrollment's joining Mac
    /// (credential-sync spec → Enrollment pairing).
    func canBeReceived(on platform: DevicePlatform, asSyncResponder: Bool = false) -> Bool {
        if self == .pairingChallenge, platform == .macOS, asSyncResponder { return true }
        switch self {
        case .pairingRequest, .pairingReveal, .pairingWithdrawal, .approvalDecision, .approvalReceipt,
             .upgradeReady, .upgradeAcknowledgement, .cardPublication:
            return platform == .macOS
        case .pairingChallenge, .approvalRequest, .approvalClosed, .upgradeOffer, .upgradeCommit:
            return platform == .iOS
        case .pairingCancellation, .pairingConfirmation, .unpairNotice, .deliveryCheck, .deliveryCheckReply:
            return true
        }
    }

    var isUpgrade: Bool { (16...19).contains(rawValue) }

    /// Pairing messages live at most as long as a session.
    public static let pairingLifetime: TimeInterval = 10 * 60
    public static let deliveryCheckLifetime: TimeInterval = 10 * 60
    public static let unpairNoticeLifetime: TimeInterval = 30 * 24 * 60 * 60
    /// Kinds 10–13 (ADR 0014).
    public static let approvalLifetime: TimeInterval = 10 * 60

    /// Delivery checks and approval requests may show a notification on an
    /// iPhone; every other kind is quiet.
    public var recordType: MessageRecordType {
        self == .deliveryCheck || self == .approvalRequest ? .alert : .quiet
    }

    /// The QR secret is the additional salt for every pairing kind.
    public var usesPreSharedKey: Bool {
        isPairing
    }

    /// Kinds 1–5 and 9, which belong to a pairing session.
    public var isPairing: Bool {
        switch self {
        case .pairingRequest, .pairingChallenge, .pairingConfirmation, .pairingCancellation, .pairingWithdrawal,
             .pairingReveal:
            return true
        case .unpairNotice, .deliveryCheck, .deliveryCheckReply, .approvalRequest, .approvalDecision, .approvalClosed,
             .approvalReceipt, .cardPublication, .upgradeOffer, .upgradeReady, .upgradeCommit, .upgradeAcknowledgement:
            return false
        }
    }

    /// Kinds 10–13, which carry remote approval (ADR 0014).
    public var isApproval: Bool {
        switch self {
        case .approvalRequest, .approvalDecision, .approvalClosed, .approvalReceipt:
            return true
        default:
            return false
        }
    }

    public var maximumLifetime: TimeInterval {
        switch self {
        case .pairingRequest, .pairingChallenge, .pairingConfirmation, .pairingCancellation, .pairingWithdrawal,
             .pairingReveal:
            return Self.pairingLifetime
        case .cardPublication, .upgradeOffer, .upgradeReady, .upgradeCommit, .upgradeAcknowledgement,
             .deliveryCheck, .deliveryCheckReply:
            return Self.deliveryCheckLifetime
        case .unpairNotice:
            return Self.unpairNoticeLifetime
        case .approvalRequest, .approvalDecision, .approvalClosed, .approvalReceipt:
            return Self.approvalLifetime
        }
    }
}

/// One message as the transport carries it: the CloudKit record's plaintext
/// fields and its HPKE body. Every plaintext field is a routing hint that the
/// recipient checks against the signed message after decryption.
public struct DeviceEnvelope: Hashable, Sendable, Codable {
    public var recordType: MessageRecordType
    /// The message ID in Base32.
    public var recordName: String
    /// The sender's device ID in Base32.
    public var sender: String
    /// The recipient's device ID in Base32; its inbox holds the record.
    public var recipient: String
    public var kind: Int64
    public var sentAt: Date
    public var expiresAt: Date
    /// Body version (1) || HPKE encapsulated key (65) || HPKE ciphertext.
    public var body: Data

    public init(recordType: MessageRecordType, recordName: String, sender: String, recipient: String,
                kind: Int64, sentAt: Date, expiresAt: Date, body: Data) {
        self.recordType = recordType
        self.recordName = recordName
        self.sender = sender
        self.recipient = recipient
        self.kind = kind
        self.sentAt = sentAt
        self.expiresAt = expiresAt
        self.body = body
    }
}

/// Why a message was refused. Refusals are never reported to the sender, and
/// callers log them without content.
public enum DeviceMessageRefusal: Error, Hashable, Sendable {
    /// A field, payload or body does not have the specified layout.
    case malformed
    case unknownKind
    /// The record type is not the one ADR 0013 gives for the kind.
    case recordTypeMismatch
    case wrongRecipient
    case decryptionFailed
    case badSignature
    /// A plaintext record field differs from the signed one.
    case routingMismatch
    case expired
    case sentInFuture
    case lifetimeTooLong
    /// The sender is not on the paired-device list and not the peer of an
    /// open pairing session.
    case unknownSender
    /// The session ID, request digest, transcript hash, role, signer, pairing
    /// ID or delivery check does not match this device's state.
    case bindingMismatch
    case replayed
    /// No open pairing session can take this message.
    case noSession
    /// This device's role in the session never receives this kind.
    case unexpectedKind
    /// The pairing request was first fetched more than 30 seconds after the
    /// QR code expired.
    case requestTooLate
    /// The card reuses a key of this device or of another paired device.
    case keyConflict
    /// The message failed to process three times.
    case repeatedFailure
}
