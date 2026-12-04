import AskKeyDevices
import CryptoKit
import Foundation
@testable import AskKeyiOSKit

/// A device identity with software P-256 keys, for tests only. It can
/// simulate a cancelled or failed Face ID prompt and keys that no longer work.
final class SoftwareIdentity: DeviceIdentity, @unchecked Sendable {
    enum ApprovalBehavior {
        case sign
        case cancel
        case fail
    }

    private let messageKey = P256.Signing.PrivateKey()
    private let agreementKey = P256.KeyAgreement.PrivateKey()
    private let approvalKey = P256.Signing.PrivateKey()
    private let lock = NSLock()
    private var unusable = false
    private var behavior = ApprovalBehavior.sign
    private var reasons: [String] = []
    private var promptHook: (@Sendable () async -> Void)?

    private let latticeMessage = try! MLDSA65.PrivateKey()
    private let latticeApproval = try! MLDSA65.PrivateKey()
    private let latticeRecipient = try! MLKEM768.PrivateKey()
    var frozenCard: DeviceCard?
    var latticeKeys: DeviceLatticeKeys? {
        try? DeviceLatticeKeys(message: latticeMessage.publicKey.rawRepresentation, recipient: latticeRecipient.publicKey.rawRepresentation,
                               approval: latticeApproval.publicKey.rawRepresentation)
    }
    func decapsulate(_ encapsulation: Data) throws -> SymmetricKey { try latticeRecipient.decapsulate(encapsulation) }
    func publicationKey(peer: P256.KeyAgreement.PublicKey, salt: Data, info: Data) throws -> SymmetricKey {
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        return try agreementKey.sharedSecretFromKeyAgreement(with: peer).hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                                                         sharedInfo: info, outputByteCount: 32)
    }

    func oldCard(platform: DevicePlatform) throws -> Data {
        var bytes = Data([1, platform.rawValue])
        withUnsafeBytes(of: UInt64(1_800_000_000).bigEndian) { bytes.append(contentsOf: $0) }
        bytes += messagePublicKey.compressedRepresentation + agreementPublicKey.compressedRepresentation + approvalPublicKey.compressedRepresentation
        return try bytes + messageKey.signature(for: Data("AskKey device card v1\0".utf8) + bytes).rawRepresentation
    }

    func makeBlobs(platform: DevicePlatform) throws -> DeviceIdentityKeyBlobs {
        let card = try frozenCard ?? DeviceCard.make(identity: self, platform: platform, createdAt: Date())
        frozenCard = card
        return DeviceIdentityKeyBlobs(message: messageKey.rawRepresentation, agreement: agreementKey.rawRepresentation,
                                      approval: approvalKey.rawRepresentation,
                                      hybrid: HybridDeviceKeyBlobs(message: latticeMessage.seedRepresentation,
                                                                   recipient: latticeRecipient.seedRepresentation,
                                                                   approval: latticeApproval.seedRepresentation, card: card))
    }
    var messagePublicKey: P256.Signing.PublicKey { messageKey.publicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { agreementKey.publicKey }
    var approvalPublicKey: P256.Signing.PublicKey { approvalKey.publicKey }
    var deviceID: DeviceID { DeviceID(messagePublicKey: messagePublicKey) }

    var isUnusable: Bool {
        get { lock.withLock { unusable } }
        set { lock.withLock { unusable = newValue } }
    }

    var approvalBehavior: ApprovalBehavior {
        get { lock.withLock { behavior } }
        set { lock.withLock { behavior = newValue } }
    }

    /// The prompt reason of every approval signature asked for.
    var approvalReasons: [String] { lock.withLock { reasons } }

    /// Runs while the simulated Face ID prompt is open, before it answers.
    var duringApprovalPrompt: (@Sendable () async -> Void)? {
        get { lock.withLock { promptHook } }
        set { lock.withLock { promptHook = newValue } }
    }

    func signWithMessageKey(_ data: Data) throws -> Data {
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        return try messageKey.signature(for: data).rawRepresentation + latticeMessage.signature(for: data)
    }

    func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        let (behavior, hook): (ApprovalBehavior, (@Sendable () async -> Void)?) = lock.withLock {
            reasons.append(reason)
            return (self.behavior, promptHook)
        }
        await hook?()
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        switch behavior {
        case .sign: return try approvalKey.signature(for: data).rawRepresentation + latticeApproval.signature(for: data)
        case .cancel: throw DeviceIdentityError.authenticationCancelled
        case .fail: throw DeviceIdentityError.authenticationFailed
        }
    }

    func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data,
                  preSharedKey: HPKEPreSharedKey?) throws -> Data {
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        var recipient: HPKE.Recipient
        if let preSharedKey {
            recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: info,
                                           encapsulatedKey: encapsulatedKey, presharedKey: preSharedKey.key,
                                           presharedKeyIdentifier: preSharedKey.identifier)
        } else {
            recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: .P256_SHA256_AES_GCM_256, info: info,
                                           encapsulatedKey: encapsulatedKey)
        }
        return try recipient.open(ciphertext)
    }
}

/// Creates software identities and restores them from their fake blobs.
final class FakeIdentityFactory: DeviceIdentityFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [Data: SoftwareIdentity] = [:]
    private var available = true
    private var creationError: DeviceIdentityError?
    private var restoreError: DeviceIdentityError?
    private(set) var createdCount = 0

    var isSecureEnclaveAvailable: Bool {
        get { lock.withLock { available } }
        set { lock.withLock { available = newValue } }
    }

    var createError: DeviceIdentityError? {
        get { lock.withLock { creationError } }
        set { lock.withLock { creationError = newValue } }
    }

    var restoringError: DeviceIdentityError? {
        get { lock.withLock { restoreError } }
        set { lock.withLock { restoreError = newValue } }
    }

    /// The identity created last.
    private(set) var latest: SoftwareIdentity?

    func create() throws -> (identity: any DeviceIdentity, blobs: DeviceIdentityKeyBlobs) {
        try lock.withLock {
            if let creationError { throw creationError }
            let identity = SoftwareIdentity()
            let blobs = try identity.makeBlobs(platform: .iOS)
            identities[blobs.message] = identity
            createdCount += 1
            latest = identity
            return (identity, blobs)
        }
    }

    func upgrade(_ legacy: DeviceIdentityKeyBlobs) throws -> DeviceIdentityKeyBlobs {
        guard let identity = try restore(legacy) as? SoftwareIdentity else { throw DeviceIdentityError.unusable }
        return try identity.makeBlobs(platform: .iOS)
    }

    func restore(_ blobs: DeviceIdentityKeyBlobs) throws -> any DeviceIdentity {
        try lock.withLock {
            if let restoreError { throw restoreError }
            guard let identity = identities[blobs.message] else { throw DeviceIdentityError.unusable }
            return identity
        }
    }
}
