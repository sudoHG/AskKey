import CryptoKit
import Foundation

/// The membership key and the epoch keys an envelope carries (credential-sync spec → Keys).
public struct SyncLibraryKeys: Sendable {
    public let membershipKey: SymmetricKey
    /// 1 to 255 epochs, each at least 1.
    public let epochKeys: [UInt32: SymmetricKey]

    public init(membershipKey: SymmetricKey, epochKeys: [UInt32: SymmetricKey]) throws {
        guard membershipKey.bitCount == 256, (1...Int(UInt8.max)).contains(epochKeys.count),
              epochKeys.allSatisfy({ $0.key >= 1 && $0.value.bitCount == 256 }) else { throw SyncRecordError.malformed }
        self.membershipKey = membershipKey
        self.epochKeys = epochKeys
    }
}

/// An envelope: library keys sealed with ADR 0015's hybrid sealing (`MessageCodec` in
/// `Messages/SealedMessage.swift`) to one recipient, with sync labels and the library ID as scope
/// (credential-sync spec → Envelopes):
///
/// ```text
/// envelopeHeader = 01 | purpose[1] | recipient[16] | transcript[32]                    50 bytes
/// context        = envelopeHeader ‖ libraryID ‖ H(P ‖ M ‖ E)                            98 bytes
/// info           = S("envelope HPKE") ‖ context
/// pskID          = S("envelope psk id") ‖ context
/// psk            = K(Z, empty, S("envelope ML-KEM psk") ‖ context, 32)
/// envelope       = 01 | E[1088] | hpkeEncapsulatedKey[65] | ciphertextWithTag
/// plaintext      = 01 | position[4] | predecessor[32] | membershipKey[32] | count[1] | (epoch[4] | epochKey[32]) * count
/// ```
public struct SyncEnvelope: Hashable, Sendable {
    public enum Purpose: UInt8, Sendable {
        /// To a member Mac.
        case member = 1
        /// To the recovery key.
        case recovery = 2
        /// This Mac's re-seal of the keys it keeps when it retires an epoch; never uploaded.
        case local = 3
    }

    /// Whom an envelope is sealed to, with what its header binds.
    public enum Recipient: Sendable {
        /// A member Mac's card; an Add envelope binds the enrollment transcript `T`.
        case member(DeviceCard, transcript: SyncDigest?)
        case recovery(SyncRecoveryPublicKeys)
        /// This Mac's own card and admission.
        case local(DeviceCard, admission: SyncDigest)
    }

    private static let encapsulationRange = 1..<1_089
    private static let encapsulatedKeyRange = 1_089..<1_154
    private static let epochEntryCount = 4 + 32
    /// One epoch: the header bytes, a 106-byte plaintext and the 16-byte tag.
    static let minimumByteCount = encapsulatedKeyRange.upperBound + 70 + epochEntryCount + 16
    public static let maximumEpochCount = 255
    public static let maximumByteCount = minimumByteCount + (maximumEpochCount - 1) * epochEntryCount

    public let bytes: Data
    /// `H(S("envelope digest") ‖ envelope)`.
    public let digest: SyncDigest

    /// Checks the layout that needs no key: the length for 1 to 255 epochs, the format byte and
    /// an uncompressed P-256 encapsulated key.
    public init(bytes: Data) throws {
        let bytes = Data(bytes)
        let key = bytes.count >= Self.minimumByteCount ? bytes.subdata(in: Self.encapsulatedKeyRange) : Data()
        guard (Self.minimumByteCount...Self.maximumByteCount).contains(bytes.count),
              (bytes.count - Self.minimumByteCount) % Self.epochEntryCount == 0,
              bytes.first == SyncLabel.formatVersion, key.first == 4,
              (try? P256.KeyAgreement.PublicKey(x963Representation: key))?.x963Representation == key else {
            throw SyncRecordError.malformed
        }
        self.bytes = bytes
        digest = SyncLabel.hash(SyncLabel.v1("envelope digest"), bytes)
    }

    /// A recovery envelope record: the name is `r_` and the envelope's digest, the body the
    /// envelope itself, unsealed, so a restore without member keys can open it.
    public init(record body: Data, name: SyncRecordName) throws {
        try self.init(bytes: body)
        guard name == .recoveryEnvelope(digest) else { throw SyncRecordError.wrongBinding }
    }

    public var recoveryRecordName: SyncRecordName { .recoveryEnvelope(digest) }

    /// Seals the keys with `position` and `predecessor`, those of the statement that will list
    /// this envelope or, for purpose 3, of this Mac's newest statement.
    public static func seal(_ keys: SyncLibraryKeys, position: UInt32, predecessor: SyncDigest, libraryID: SyncID,
                            to recipient: Recipient) throws -> SyncEnvelope {
        let parts: (Purpose, Data, SyncDigest?, P256.KeyAgreement.PublicKey, Data?) = switch recipient {
        case .member(let card, let bound):
            (.member, card.deviceID.rawValue, bound, card.agreementPublicKey, card.latticeKeys?.recipient)
        case .recovery(let keys):
            (.recovery, keys.recipientID, nil, keys.agreementKey, keys.latticeKey)
        case .local(let card, let admission):
            (.local, card.deviceID.rawValue, admission, card.agreementPublicKey, card.latticeKeys?.recipient)
        }
        let (purpose, id, transcript, agreement, lattice) = parts
        guard #available(macOS 26, iOS 26, *), let lattice,
              let recipientKey = MLKEMKeyValidation.publicKey(lattice) else { throw SyncRecordError.malformed }
        let plaintext = try plaintext(keys, position: position, predecessor: predecessor)
        let kem = try recipientKey.encapsulate()
        let (info, psk) = parameters(header: header(purpose: purpose, recipient: id, transcript: transcript), libraryID: libraryID,
                                     curve: agreement.compressedRepresentation, lattice: lattice,
                                     encapsulation: kem.encapsulated, secret: kem.sharedSecret)
        var sender = try HPKE.Sender(recipientKey: agreement, ciphersuite: MessageCodec.ciphersuite, info: info,
                                     presharedKey: psk.key, presharedKeyIdentifier: psk.identifier)
        let ciphertext = try sender.seal(plaintext)
        return try SyncEnvelope(bytes: Data([SyncLabel.formatVersion]) + kem.encapsulated + sender.encapsulatedKey + ciphertext)
    }

    /// Opens a purpose 1 envelope (`transcript` is `T` for an Add envelope, nil otherwise) or a
    /// purpose 3 one (`transcript` is this Mac's admission) with the Mac's own keys. Throws
    /// `DeviceIdentityError` when this Mac's key no longer works.
    public func open(identity: any DeviceIdentity, purpose: Purpose, transcript: SyncDigest?,
                     libraryID: SyncID) throws -> SyncOpenedEnvelope {
        guard purpose != .recovery, let lattice = identity.latticeKeys?.recipient else { throw SyncRecordError.doesNotOpen }
        let header = Self.header(purpose: purpose, recipient: identity.deviceID.rawValue, transcript: transcript)
        let plaintext: Data
        do {
            let (info, psk) = Self.parameters(header: header, libraryID: libraryID,
                                              curve: identity.agreementPublicKey.compressedRepresentation, lattice: lattice,
                                              encapsulation: encapsulation, secret: try identity.decapsulate(encapsulation))
            plaintext = try identity.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: psk)
        } catch let error as DeviceIdentityError {
            throw error
        } catch {
            throw SyncRecordError.doesNotOpen
        }
        return try SyncOpenedEnvelope(plaintext: plaintext, purpose: purpose, libraryID: libraryID, envelopeDigest: digest)
    }

    /// Opens a purpose 2 envelope with the recovery key's software keys.
    public func open(recoveryKey: SyncRecoveryKey) throws -> SyncOpenedEnvelope {
        let keys = recoveryKey.publicKeys
        let header = Self.header(purpose: .recovery, recipient: keys.recipientID, transcript: nil)
        let plaintext: Data
        do {
            let (info, psk) = Self.parameters(header: header, libraryID: recoveryKey.libraryID, curve: Data(keys.bytes.prefix(33)),
                                              lattice: keys.latticeKey, encapsulation: encapsulation,
                                              secret: try recoveryKey.decapsulate(encapsulation))
            var recipient = try HPKE.Recipient(privateKey: recoveryKey.agreementKey, ciphersuite: MessageCodec.ciphersuite,
                                               info: info, encapsulatedKey: encapsulatedKey, presharedKey: psk.key,
                                               presharedKeyIdentifier: psk.identifier)
            plaintext = try recipient.open(ciphertext)
        } catch {
            throw SyncRecordError.doesNotOpen
        }
        return try SyncOpenedEnvelope(plaintext: plaintext, purpose: .recovery, libraryID: recoveryKey.libraryID,
                                      envelopeDigest: digest)
    }

    private var encapsulation: Data { bytes.subdata(in: Self.encapsulationRange) }
    private var encapsulatedKey: Data { bytes.subdata(in: Self.encapsulatedKeyRange) }
    private var ciphertext: Data { bytes.subdata(in: Self.encapsulatedKeyRange.upperBound..<bytes.count) }

    /// `01 | purpose[1] | recipient[16] | transcript[32]`; the transcript is zeros unless bound.
    static func header(purpose: Purpose, recipient: Data, transcript: SyncDigest?) -> Data {
        Data([SyncLabel.formatVersion, purpose.rawValue]) + recipient + (transcript ?? .zero).rawValue
    }

    /// The HPKE info and pre-shared key for a header, as `MessageCodec.parameters` derives ADR
    /// 0015's, with sync labels, the library ID as scope and an empty salt.
    static func parameters(header: Data, libraryID: SyncID, curve: Data, lattice: Data, encapsulation: Data,
                           secret: SymmetricKey) -> (info: Data, psk: HPKEPreSharedKey) {
        let context = header + libraryID.rawValue + SyncLabel.hash(curve + lattice + encapsulation).rawValue
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data(),
                                         info: SyncLabel.v1("envelope ML-KEM psk") + context, outputByteCount: 32)
        return (SyncLabel.v1("envelope HPKE") + context,
                HPKEPreSharedKey(key: key, identifier: SyncLabel.v1("envelope psk id") + context))
    }

    private static func plaintext(_ keys: SyncLibraryKeys, position: UInt32, predecessor: SyncDigest) throws -> Data {
        guard (position == 0) == (predecessor == .zero) else { throw SyncRecordError.malformed }
        var writer = ByteWriter()
        writer.append(SyncLabel.formatVersion)
        writer.appendUInt32(position)
        writer.append(predecessor.rawValue)
        writer.append(keys.membershipKey.withUnsafeBytes { Data($0) })
        writer.append(UInt8(keys.epochKeys.count))
        for (epoch, key) in keys.epochKeys.sorted(by: { $0.key < $1.key }) {
            writer.appendUInt32(epoch)
            writer.append(key.withUnsafeBytes { Data($0) })
        }
        return writer.data
    }
}

/// What an envelope holds before the statement that lists it is verified. Its membership record
/// key opens statement records and the tip, only to read and verify that statement; `accept`
/// releases the keys.
public struct SyncOpenedEnvelope: Sendable {
    public let purpose: SyncEnvelope.Purpose
    public let libraryID: SyncID
    public let envelopeDigest: SyncDigest
    public let position: UInt32
    public let predecessor: SyncDigest
    private let keys: SyncLibraryKeys

    init(plaintext: Data, purpose: SyncEnvelope.Purpose, libraryID: SyncID, envelopeDigest: SyncDigest) throws {
        var reader = ByteReader(plaintext)
        do {
            guard try reader.readByte() == SyncLabel.formatVersion else { throw SyncRecordError.malformed }
            position = try reader.readUInt32()
            predecessor = try reader.readDigest()
            let membershipKey = SymmetricKey(data: try reader.readBytes(32))
            let entries = try (0..<reader.readByte()).map { _ in (try reader.readUInt32(), SymmetricKey(data: try reader.readBytes(32))) }
            try reader.finish()
            guard (position == 0) == (predecessor == .zero), zip(entries, entries.dropFirst()).allSatisfy({ $0.0 < $1.0 })
            else { throw SyncRecordError.malformed }
            keys = try SyncLibraryKeys(membershipKey: membershipKey, epochKeys: Dictionary(uniqueKeysWithValues: entries))
        } catch {
            throw SyncRecordError.malformed
        }
        self.purpose = purpose
        self.libraryID = libraryID
        self.envelopeDigest = envelopeDigest
    }

    /// `K(membershipKey, libraryID, S("membership record key"), 32)`, which opens statements and the tip.
    public var membershipRecordKey: SymmetricKey {
        SyncKeys.membershipRecordKey(membershipKey: keys.membershipKey, libraryID: libraryID)
    }

    /// Releases the keys only if the statement is in this library, has the envelope's position and
    /// predecessor, verifies under its signer's card, and lists this envelope: purpose 1 among its
    /// envelopes, purpose 2 as its recovery envelope. No statement lists a purpose 3 envelope; its
    /// statement is the one in `sync_chain` it was re-sealed at.
    public func accept(_ statement: SyncStatement, signerCard: DeviceCard) throws -> SyncLibraryKeys {
        let listed = switch purpose {
        case .member: statement.envelopes.contains { $0.digest == envelopeDigest }
        case .recovery: statement.recoveryEnvelope == envelopeDigest
        case .local: true
        }
        guard listed, statement.libraryID == libraryID, statement.position == position, statement.predecessor == predecessor,
              statement.hasValidSignatures(from: signerCard) else { throw SyncRecordError.wrongBinding }
        return keys
    }
}
