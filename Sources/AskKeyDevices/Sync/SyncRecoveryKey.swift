import CryptoKit
import Foundation

/// A recovery key's public keys as a statement carries them: `p256[33] ‖ mlkem[1184]`, the
/// compressed P-256 agreement key and the raw ML-KEM-768 key (credential-sync spec → Recovery key).
public struct SyncRecoveryPublicKeys: Hashable, Sendable {
    public static let byteCount = 33 + 1_184

    public let bytes: Data

    /// Accepts only canonical encodings of two valid keys.
    public init(bytes: Data) throws {
        let bytes = Data(bytes)
        guard #available(macOS 26, iOS 26, *), bytes.count == Self.byteCount,
              let curve = try? P256.KeyAgreement.PublicKey(compressedRepresentation: bytes.prefix(33)),
              curve.compressedRepresentation == bytes.prefix(33), Self.passesModulusCheck(bytes.suffix(1_184)),
              let lattice = try? MLKEM768.PublicKey(rawRepresentation: bytes.suffix(1_184)),
              lattice.rawRepresentation == bytes.suffix(1_184) else { throw SyncRecordError.malformed }
        self.bytes = bytes
    }

    /// FIPS 203's encapsulation key check, which CryptoKit's initializer does not make: every
    /// 12-bit coefficient packed in the first 1,152 bytes is below q = 3,329.
    private static func passesModulusCheck(_ key: Data) -> Bool {
        let bytes = [UInt16](key.prefix(1_152).map(UInt16.init))
        return stride(from: 0, to: bytes.count, by: 3).allSatisfy { (index: Int) -> Bool in
            let first: UInt16 = bytes[index] | (bytes[index + 1] & 0x0F) << 8
            let second: UInt16 = bytes[index + 1] >> 4 | bytes[index + 2] << 4
            return first < 3_329 && second < 3_329
        }
    }

    var agreementKey: P256.KeyAgreement.PublicKey {
        // The initializer checked the encoding.
        try! P256.KeyAgreement.PublicKey(compressedRepresentation: bytes.prefix(33))
    }

    var latticeKey: Data { Data(bytes.suffix(1_184)) }

    /// The envelope header's `recipient` for purpose 2.
    public var recipientID: Data { Self.recipientID(of: bytes) }

    /// The first 16 bytes of `H(S("recovery recipient") ‖ p256[33] ‖ mlkem[1184])`.
    static func recipientID(of bytes: Data) -> Data {
        Data(SyncLabel.hash(SyncLabel.v1("recovery recipient"), bytes).rawValue.prefix(16))
    }
}

/// The software keys derived from a recovery key's 16-byte secret for one library. They are held
/// in memory only while a key is created or a restore runs; the Vault parses and generates the
/// secret in ADR 0012's format.
public struct SyncRecoveryKey: Sendable {
    public static let secretByteCount = 16

    public let libraryID: SyncID
    public let publicKeys: SyncRecoveryPublicKeys
    let agreementKey: P256.KeyAgreement.PrivateKey
    /// `seed = K(s, libraryID, S("recovery ML-KEM-768"), 64)`.
    let latticeSeed: Data
    /// `K(s, libraryID, S("recovery anchor key"), 32)`.
    let anchorKey: SymmetricKey

    /// P-256: the first `d = K(s, libraryID, S("recovery P-256") ‖ u8(c), 32)`, for `c` = 0…255,
    /// that CryptoKit accepts as a scalar.
    public init(secret: Data, libraryID: SyncID) throws {
        guard #available(macOS 26, iOS 26, *), secret.count == Self.secretByteCount else { throw SyncRecordError.malformed }
        let key = SymmetricKey(data: secret)
        func derive(_ label: String, _ suffix: [UInt8] = [], count: Int) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: libraryID.rawValue, info: SyncLabel.v1(label) + suffix,
                                   outputByteCount: count).withUnsafeBytes { Data($0) }
        }
        guard let agreementKey = (0...UInt8.max).lazy.compactMap({
            try? P256.KeyAgreement.PrivateKey(rawRepresentation: derive("recovery P-256", [$0], count: 32))
        }).first else { throw SyncRecordError.malformed }
        latticeSeed = derive("recovery ML-KEM-768", count: 64)
        let lattice = try MLKEM768.PrivateKey(seedRepresentation: latticeSeed, publicKey: nil)
        anchorKey = SymmetricKey(data: derive("recovery anchor key", count: 32))
        publicKeys = try SyncRecoveryPublicKeys(bytes: agreementKey.publicKey.compressedRepresentation
                                                + lattice.publicKey.rawRepresentation)
        self.agreementKey = agreementKey
        self.libraryID = libraryID
    }

    /// `MAC(anchorKey, S("recovery anchor") ‖ libraryID ‖ foundDigest ‖ prefix)`, where `prefix` is
    /// the setting statement's bytes from its format byte up to the anchor field.
    func anchor(foundDigest: SyncDigest, prefix: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: anchorMessage(foundDigest: foundDigest, prefix: prefix), using: anchorKey))
    }

    /// The statement sets these public keys in this library, and its anchor is this key's MAC over
    /// the statement's prefix and the library's Found digest. An anchor copied into a sibling fails.
    public func anchors(_ statement: SyncStatement, foundDigest: SyncDigest) -> Bool {
        guard statement.libraryID == libraryID, statement.body.recoveryKeysSet == publicKeys,
              let anchor = statement.recoveryAnchor, let prefix = statement.anchoredPrefix else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(anchor, authenticating: anchorMessage(foundDigest: foundDigest, prefix: prefix),
                                                      using: anchorKey)
    }

    private func anchorMessage(foundDigest: SyncDigest, prefix: Data) -> Data {
        SyncLabel.v1("recovery anchor") + libraryID.rawValue + foundDigest.rawValue + prefix
    }

    /// Decapsulates an envelope's ML-KEM ciphertext with the derived software key.
    func decapsulate(_ encapsulation: Data) throws -> SymmetricKey {
        guard #available(macOS 26, iOS 26, *) else { throw SyncRecordError.doesNotOpen }
        return try MLKEM768.PrivateKey(seedRepresentation: latticeSeed, publicKey: nil).decapsulate(encapsulation)
    }
}
