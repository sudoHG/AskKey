import CryptoKit
import CryptoTokenKit
import Foundation
import LocalAuthentication
import Security

/// The six Secure Enclave keys of a v2 device. Restore checks their public
/// keys against the installation's signed card without prompting for consent.
/// Each approval statement gets one new authentication context for both
/// signatures, invalidated on every exit.
public final class SecureEnclaveDeviceIdentity: DeviceIdentity, @unchecked Sendable {
    public static var isAvailable: Bool { SecureEnclave.isAvailable }

    public private(set) var keyBlobs: DeviceIdentityKeyBlobs
    public let messagePublicKey: P256.Signing.PublicKey
    public let agreementPublicKey: P256.KeyAgreement.PublicKey
    public let approvalPublicKey: P256.Signing.PublicKey
    private let messageKey: SecureEnclave.P256.Signing.PrivateKey
    private let agreementKey: SecureEnclave.P256.KeyAgreement.PrivateKey

    public private(set) var latticeKeys: DeviceLatticeKeys?
    public var frozenCard: DeviceCard? { keyBlobs.hybrid?.card }
    private var latticeMessageBlob: Data?
    private var latticeRecipientBlob: Data?

    private init(keyBlobs: DeviceIdentityKeyBlobs, messageKey: SecureEnclave.P256.Signing.PrivateKey,
                 agreementKey: SecureEnclave.P256.KeyAgreement.PrivateKey,
                 approvalPublicKey: P256.Signing.PublicKey) {
        self.keyBlobs = keyBlobs
        self.messageKey = messageKey
        self.agreementKey = agreementKey
        messagePublicKey = messageKey.publicKey
        agreementPublicKey = agreementKey.publicKey
        self.approvalPublicKey = approvalPublicKey
    }

    /// Creates the six protected keys and freezes their signed card. The caller stores `keyBlobs`.
    public static func create(protections: DeviceKeyProtections, platform: DevicePlatform? = nil) throws -> SecureEnclaveDeviceIdentity {
        guard isAvailable else { throw DeviceIdentityError.secureEnclaveUnavailable }
        do {
            let message = try SecureEnclave.P256.Signing.PrivateKey(
                compactRepresentable: false, accessControl: accessControl(protections.message))
            let agreement = try SecureEnclave.P256.KeyAgreement.PrivateKey(
                compactRepresentable: false, accessControl: accessControl(protections.agreement))
            let approval = try SecureEnclave.P256.Signing.PrivateKey(
                compactRepresentable: false, accessControl: accessControl(protections.approval))
            let blobs = DeviceIdentityKeyBlobs(message: message.dataRepresentation,
                                               agreement: agreement.dataRepresentation,
                                               approval: approval.dataRepresentation)
            return try upgrade(from: blobs, protections: protections, platform: platform ?? nativePlatform)
        } catch {
            throw DeviceIdentityError.keyCreationFailed
        }
    }

    private static var nativePlatform: DevicePlatform {
        #if os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }

    public static func upgrade(from legacy: DeviceIdentityKeyBlobs, protections: DeviceKeyProtections,
                               platform: DevicePlatform) throws -> SecureEnclaveDeviceIdentity {
        guard #available(macOS 26, iOS 26, *), legacy.hybrid == nil else { throw DeviceIdentityError.unusable }
        do {
            let identity = try restoreCurve(from: legacy)
            let message = try SecureEnclave.MLDSA65.PrivateKey(accessControl: accessControl(protections.message))
            let recipient = try SecureEnclave.MLKEM768.PrivateKey(accessControl: accessControl(protections.agreement))
            let approval = try SecureEnclave.MLDSA65.PrivateKey(accessControl: accessControl(protections.approval))
            identity.latticeKeys = try DeviceLatticeKeys(message: message.publicKey.rawRepresentation,
                                                          recipient: recipient.publicKey.rawRepresentation,
                                                          approval: approval.publicKey.rawRepresentation)
            identity.latticeMessageBlob = message.dataRepresentation
            identity.latticeRecipientBlob = recipient.dataRepresentation
            let card = try DeviceCard.make(identity: identity, platform: platform, createdAt: Date())
            let hybrid = HybridDeviceKeyBlobs(message: message.dataRepresentation, recipient: recipient.dataRepresentation,
                                              approval: approval.dataRepresentation, card: card)
            identity.keyBlobs = DeviceIdentityKeyBlobs(message: legacy.message, agreement: legacy.agreement,
                                                       approval: legacy.approval, hybrid: hybrid)
            return identity
        } catch { throw classify(error) }
    }

    public static func restore(from blobs: DeviceIdentityKeyBlobs, operationalOnly: Bool = false) throws -> SecureEnclaveDeviceIdentity {
        guard #available(macOS 26, iOS 26, *), let hybrid = blobs.hybrid, let keys = hybrid.card.latticeKeys else {
            throw DeviceIdentityError.unusable
        }
        do {
            let identity = try restoreCurve(from: blobs, operationalOnly: operationalOnly)
            let message = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: hybrid.message)
            let recipient = try SecureEnclave.MLKEM768.PrivateKey(dataRepresentation: hybrid.recipient)
            guard hybrid.card.messagePublicKey.compressedRepresentation == identity.messagePublicKey.compressedRepresentation,
                  hybrid.card.agreementPublicKey.compressedRepresentation == identity.agreementPublicKey.compressedRepresentation,
                  hybrid.card.approvalPublicKey.compressedRepresentation == identity.approvalPublicKey.compressedRepresentation,
                  keys.message == message.publicKey.rawRepresentation, keys.recipient == recipient.publicKey.rawRepresentation,
                  try operationalOnly || keys.approval == SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: hybrid.approval).publicKey.rawRepresentation
            else { throw DeviceIdentityError.unusable }
            identity.latticeKeys = keys
            identity.latticeMessageBlob = hybrid.message
            identity.latticeRecipientBlob = hybrid.recipient
            identity.canApprove = !operationalOnly
            return identity
        } catch { throw classify(error) }
    }

    private var canApprove = true

    public func publicationKey(peer: P256.KeyAgreement.PublicKey, salt: Data, info: Data) throws -> SymmetricKey {
        do {
            return try agreementKey.sharedSecretFromKeyAgreement(with: peer)
                .hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 32)
        } catch { throw Self.classify(error) }
    }

    public func decapsulate(_ encapsulation: Data) throws -> SymmetricKey {
        guard #available(macOS 26, iOS 26, *), let latticeRecipientBlob else { throw DeviceIdentityError.unusable }
        do { return try SecureEnclave.MLKEM768.PrivateKey(dataRepresentation: latticeRecipientBlob).decapsulate(encapsulation) }
        catch { throw Self.classify(error) }
    }

    /// Restores the keys from their blobs. A blob that no longer restores,
    /// for example one copied to another Mac, makes the identity unusable.
    private static func restoreCurve(from blobs: DeviceIdentityKeyBlobs, operationalOnly: Bool = false) throws -> SecureEnclaveDeviceIdentity {
        guard isAvailable else { throw DeviceIdentityError.secureEnclaveUnavailable }
        do {
            let message = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blobs.message)
            let agreement = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blobs.agreement)
            // Restoring reads only the public key; using the key needs a context.
            let approval: P256.Signing.PublicKey
            if operationalOnly {
                guard let card = blobs.hybrid?.card else { throw DeviceIdentityError.unusable }
                approval = card.approvalPublicKey
            } else {
                approval = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blobs.approval).publicKey
            }
            return SecureEnclaveDeviceIdentity(keyBlobs: blobs, messageKey: message, agreementKey: agreement,
                                               approvalPublicKey: approval)
        } catch {
            throw classify(error)
        }
    }

    public func signWithMessageKey(_ data: Data) throws -> Data {
        do {
            guard #available(macOS 26, iOS 26, *), let latticeMessageBlob else { throw DeviceIdentityError.unusable }
            let lattice = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: latticeMessageBlob)
            return try messageKey.signature(for: data).rawRepresentation + lattice.signature(for: data)
        } catch {
            throw Self.classify(error)
        }
    }

    public func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        guard #available(macOS 26, iOS 26, *), canApprove, let pq = keyBlobs.hybrid?.approval else { throw DeviceIdentityError.unusable }
        let blob = keyBlobs.approval
        // A biometric signature blocks its thread until the person answers.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                context.localizedFallbackTitle = ""
                context.localizedReason = reason
                defer { context.invalidate() }
                do {
                    let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob,
                                                                        authenticationContext: context)
                    let lattice = try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: pq, authenticationContext: context)
                    continuation.resume(returning: try key.signature(for: data).rawRepresentation + lattice.signature(for: data))
                } catch {
                    continuation.resume(throwing: Self.classify(error))
                }
            }
        }
    }

    public func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data,
                         preSharedKey: HPKEPreSharedKey?) throws -> Data {
        guard let preSharedKey else { throw DeviceMessageRefusal.malformed }
        var recipient: HPKE.Recipient
        do {
            // The module checks that the encapsulated key is a valid P-256
            // point before calling, so a failure here comes from the key.
            recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: .P256_SHA256_AES_GCM_256,
                                               info: info, encapsulatedKey: encapsulatedKey,
                                               presharedKey: preSharedKey.key,
                                               presharedKeyIdentifier: preSharedKey.identifier)
        } catch {
            throw Self.classify(error)
        }
        return try recipient.open(ciphertext)
    }

    private static func accessControl(_ protection: DeviceKeyProtection) throws -> SecAccessControl {
        let accessibility: CFString
        switch protection.accessibility {
        case .afterFirstUnlockThisDeviceOnly: accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case .whenUnlockedThisDeviceOnly: accessibility = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
        if protection.authentication == .biometryCurrentSet {
            flags.insert(.biometryCurrentSet)
        }
        guard let control = SecAccessControlCreateWithFlags(nil, accessibility, flags, nil) else {
            throw DeviceIdentityError.keyCreationFailed
        }
        return control
    }

    /// Maps a Secure Enclave failure. Cancelled or failed authentication can
    /// be retried; anything else means the key no longer works.
    static func classify(_ error: Error) -> DeviceIdentityError {
        if let identityError = error as? DeviceIdentityError { return identityError }
        var pending: [NSError] = [error as NSError]
        while let nsError = pending.popLast() {
            if nsError.domain == NSOSStatusErrorDomain {
                switch OSStatus(nsError.code) {
                case errSecInteractionNotAllowed, errSecNotAvailable: return .authenticationUnavailable
                case errSecUserCanceled: return .authenticationCancelled
                case errSecAuthFailed: return .authenticationFailed
                default: break
                }
            }
            if nsError.domain == LAErrorDomain {
                switch LAError.Code(rawValue: nsError.code) {
                case .userCancel, .appCancel, .systemCancel, .userFallback, .notInteractive:
                    return .authenticationCancelled
                case .authenticationFailed, .biometryLockout:
                    return .authenticationFailed
                case .biometryNotAvailable:
                    return .authenticationUnavailable
                default:
                    return .unusable
                }
            }
            if nsError.domain == TKError.errorDomain {
                switch TKError.Code(rawValue: nsError.code) {
                case .canceledByUser:
                    return .authenticationCancelled
                case .authenticationFailed, .authenticationNeeded:
                    return .authenticationFailed
                default:
                    break
                }
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                pending.append(underlying)
            }
        }
        return .unusable
    }
}
