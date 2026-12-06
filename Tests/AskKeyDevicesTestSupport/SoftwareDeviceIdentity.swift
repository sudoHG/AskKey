import AskKeyDevices
import CryptoKit
import Foundation

/// A device identity with software P-256 keys, for tests only. It can
/// simulate a cancelled or failed approval prompt and a key that no longer
/// works. Shipped builds never use software keys.
public final class SoftwareDeviceIdentity: DeviceIdentity, @unchecked Sendable {
    public enum ApprovalBehavior: Sendable {
        case sign
        case cancel
        case fail
    }

    private let messageKey: P256.Signing.PrivateKey
    private let agreementKey: P256.KeyAgreement.PrivateKey
    private let approvalKey: P256.Signing.PrivateKey
    private let lock = NSLock()
    private var unusable = false
    public var messageSigningError: DeviceIdentityError?
    public var beforePublicationKey: (@Sendable () -> Void)?
    /// Runs before each ML-KEM decapsulation, while a received message is being opened.
    public var beforeDecapsulation: (@Sendable () -> Void)?
    private var behavior = ApprovalBehavior.sign
    private var reasons: [String] = []
    private var promptHook: (@Sendable () async -> Void)?

    public init() {
        messageKey = P256.Signing.PrivateKey()
        agreementKey = P256.KeyAgreement.PrivateKey()
        approvalKey = P256.Signing.PrivateKey()
    }

    /// Fixed keys, for test vectors.
    public init(messageKey: P256.Signing.PrivateKey, agreementKey: P256.KeyAgreement.PrivateKey,
                approvalKey: P256.Signing.PrivateKey, recipientSeed: Data? = nil) {
        if let recipientSeed { self.recipientSeed = recipientSeed }
        self.messageKey = messageKey
        self.agreementKey = agreementKey
        self.approvalKey = approvalKey
    }

    public var messagePublicKey: P256.Signing.PublicKey { messageKey.publicKey }
    public var agreementPublicKey: P256.KeyAgreement.PublicKey { agreementKey.publicKey }
    public var approvalPublicKey: P256.Signing.PublicKey { approvalKey.publicKey }
    public var deviceID: DeviceID { DeviceID(messagePublicKey: messagePublicKey) }

    private var messageSeed = RandomSeed.dsa()
    private var recipientSeed = RandomSeed.kem()
    private var approvalSeed = RandomSeed.dsa()
    public private(set) var frozenCard: DeviceCard?
    public func legacyCardBytes(platform: DevicePlatform, at seconds: UInt64) throws -> Data {
        var bytes = Data([1, platform.rawValue])
        withUnsafeBytes(of: seconds.bigEndian) { bytes.append(contentsOf: $0) }
        bytes += messagePublicKey.compressedRepresentation + agreementPublicKey.compressedRepresentation + approvalPublicKey.compressedRepresentation
        return try bytes + messageKey.signature(for: Data("AskKey device card v1\0".utf8) + bytes).rawRepresentation
    }

    public func freeze(platform: DevicePlatform, date: Date = Date()) throws {
        if frozenCard == nil { frozenCard = try DeviceCard.make(identity: self, platform: platform, createdAt: date) }
    }

    public func storedBlobs(platform: DevicePlatform) throws -> DeviceIdentityKeyBlobs {
        try freeze(platform: platform)
        return DeviceIdentityKeyBlobs(message: messageKey.rawRepresentation, agreement: agreementKey.rawRepresentation,
                                      approval: approvalKey.rawRepresentation,
                                      hybrid: HybridDeviceKeyBlobs(message: messageSeed, recipient: recipientSeed,
                                                                   approval: approvalSeed, card: frozenCard!))
    }

    public func restoreHybrid(_ blobs: DeviceIdentityKeyBlobs) throws {
        guard let hybrid = blobs.hybrid else { throw DeviceIdentityError.unusable }
        messageSeed = hybrid.message
        recipientSeed = hybrid.recipient
        approvalSeed = hybrid.approval
        frozenCard = hybrid.card
        guard latticeKeys == hybrid.card.latticeKeys else { throw DeviceIdentityError.unusable }
    }

    public var latticeKeys: DeviceLatticeKeys? {
        guard #available(macOS 26, iOS 26, *) else { return nil }
        return try? DeviceLatticeKeys(message: MLDSA65.PrivateKey(seedRepresentation: messageSeed, publicKey: nil).publicKey.rawRepresentation,
                                      recipient: MLKEM768.PrivateKey(seedRepresentation: recipientSeed, publicKey: nil).publicKey.rawRepresentation,
                                      approval: MLDSA65.PrivateKey(seedRepresentation: approvalSeed, publicKey: nil).publicKey.rawRepresentation)
    }

    public func decapsulate(_ encapsulation: Data) throws -> SymmetricKey {
        beforeDecapsulation?()
        guard #available(macOS 26, iOS 26, *), !isUnusable else { throw DeviceIdentityError.unusable }
        return try MLKEM768.PrivateKey(seedRepresentation: recipientSeed, publicKey: nil).decapsulate(encapsulation)
    }

    public func publicationKey(peer: P256.KeyAgreement.PublicKey, salt: Data, info: Data) throws -> SymmetricKey {
        beforePublicationKey?()
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        return try agreementKey.sharedSecretFromKeyAgreement(with: peer).hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                                                         sharedInfo: info, outputByteCount: 32)
    }

    private func latticeSignature(_ data: Data, seed: Data) throws -> Data {
        guard #available(macOS 26, iOS 26, *) else { throw DeviceIdentityError.unusable }
        return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil).signature(for: data)
    }

    /// Makes every key operation fail as `DeviceIdentityError.unusable`.
    public var isUnusable: Bool {
        get { lock.withLock { unusable } }
        set { lock.withLock { unusable = newValue } }
    }

    /// What the next approval prompts do.
    public var approvalBehavior: ApprovalBehavior {
        get { lock.withLock { behavior } }
        set { lock.withLock { behavior = newValue } }
    }

    /// Runs while the approval prompt is up, before the signature is made,
    /// for example to let time pass or to hold the prompt open by suspending.
    public var duringApprovalPrompt: (@Sendable () async -> Void)? {
        get { lock.withLock { promptHook } }
        set { lock.withLock { promptHook = newValue } }
    }

    /// The prompt reason of every approval signature requested so far.
    public var approvalReasons: [String] { lock.withLock { reasons } }

    public func signWithMessageKey(_ data: Data) throws -> Data {
        if let messageSigningError { throw messageSigningError }
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        return try messageKey.signature(for: data).rawRepresentation + latticeSignature(data, seed: messageSeed)
    }

    public func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        let (behavior, hook): (ApprovalBehavior, (@Sendable () async -> Void)?) = lock.withLock {
            reasons.append(reason)
            return (unusable ? .fail : self.behavior, promptHook)
        }
        await hook?()
        guard !isUnusable else { throw DeviceIdentityError.unusable }
        switch behavior {
        case .sign: return try approvalKey.signature(for: data).rawRepresentation + latticeSignature(data, seed: approvalSeed)
        case .cancel: throw DeviceIdentityError.authenticationCancelled
        case .fail: throw DeviceIdentityError.authenticationFailed
        }
    }

    public func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data,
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

private enum RandomSeed {
    static func dsa() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
    static func kem() -> Data { dsa() + dsa() }
}
