import CryptoKit
import Foundation

/// Why a sync record or structure was refused. Each one sets the record aside.
public enum SyncRecordError: Error, Equatable, Sendable {
    /// The layout, a field or a rule of the sync specification is violated.
    case malformed
    /// AES-GCM did not open the sealed bytes under this key, name and epoch.
    case doesNotOpen
    /// What opened names another library, item or head than the record, or another epoch.
    case wrongBinding
}

/// What a reader got: the structure, or a newer format it keeps unverified and never applies,
/// sets aside, repairs or overwrites (credential-sync spec → Conventions → Newer formats).
public enum SyncOpened<Value> {
    case current(Value)
    case newer
}

extension SyncOpened: Equatable where Value: Equatable {}
extension SyncOpened: Sendable where Value: Sendable {}

/// The keys derived from library secrets (credential-sync spec → Keys).
public enum SyncKeys {
    /// `K(E(e), libraryID, S("content key") ‖ u32(e), 32)`. It seals items and heads.
    public static func contentKey(epochKey: SymmetricKey, libraryID: SyncID, epoch: UInt32) -> SymmetricKey {
        var info = ByteWriter()
        info.append(SyncLabel.v1("content key"))
        info.appendUInt32(epoch)
        return derive(epochKey, salt: libraryID.rawValue, info: info.data)
    }

    /// `K(membershipKey, libraryID, S("membership record key"), 32)`. It seals statements and the tip.
    public static func membershipRecordKey(membershipKey: SymmetricKey, libraryID: SyncID) -> SymmetricKey {
        derive(membershipKey, salt: libraryID.rawValue, info: SyncLabel.v1("membership record key"))
    }

    /// `K(vaultKey, empty, S("local table key"), 32)`. It seals sync table rows and never leaves the Mac.
    public static func localTableKey(vaultKey: SymmetricKey) -> SymmetricKey {
        derive(vaultKey, salt: Data(), info: SyncLabel.v1("local table key"))
    }

    private static func derive(_ key: SymmetricKey, salt: Data, info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: info, outputByteCount: 32)
    }
}

/// AES-256-GCM sealing of sync records, item padding and the asset threshold
/// (credential-sync spec → Sealed records).
public enum SyncSealing {
    /// The fixed reader limit on an item's padded size, 32 MiB.
    public static let maximumPaddedCount = 32 << 20
    public static let minimumPaddedCount = 4_096
    /// The 12-byte nonce and the 16-byte tag.
    public static let overhead = 28
    /// Sealed bytes over this go into `bodyAsset`, the rest into `body`.
    public static let assetThreshold = 900_000

    public static func usesAsset(sealedCount: Int) -> Bool { sealedCount > assetThreshold }

    /// The largest sealed body a reader opens, checked before opening: 32 MiB + 28 bytes for
    /// `SyncItem` and `SyncHead`, 8 MiB + 64 KiB for `SyncMember` (statements and the tip).
    public static func maximumSealedCount(for type: SyncRecordType) -> Int {
        switch type {
        case .item, .head: maximumPaddedCount + overhead
        case .member: (8 << 20) + (64 << 10)
        }
    }

    /// `S("record") ‖ libraryID ‖ u8(type) ‖ u8(len(recordName)) ‖ recordName ‖ u16(formatVersion) ‖ u32(epoch)`.
    static func additionalData(libraryID: SyncID, name: SyncRecordName, epoch: UInt32) -> Data {
        let text = Data(name.text.utf8)
        var writer = ByteWriter()
        writer.append(SyncLabel.v1("record"))
        writer.append(libraryID.rawValue)
        writer.append(name.recordType.rawValue)
        writer.append(UInt8(text.count))
        writer.append(text)
        writer.appendUInt16(UInt16(SyncLabel.formatVersion))
        writer.appendUInt32(epoch)
        return writer.data
    }

    /// Seals a head, statement or tip, or an item's padded plaintext, with a fresh random nonce:
    /// `nonce[12] ‖ ciphertext ‖ tag[16]`. Items and heads use their wrap epoch's content key,
    /// statements and the tip epoch 0 and the membership record key. Refuses a plaintext whose
    /// sealed body would exceed the reader limit for the record type.
    public static func seal(_ plaintext: Data, key: SymmetricKey, libraryID: SyncID, name: SyncRecordName,
                            epoch: UInt32) throws -> Data {
        try seal(plaintext, key: key, libraryID: libraryID, name: name, epoch: epoch, nonce: AES.GCM.Nonce())
    }

    static func seal(_ plaintext: Data, key: SymmetricKey, libraryID: SyncID, name: SyncRecordName, epoch: UInt32,
                     nonce: AES.GCM.Nonce) throws -> Data {
        guard try plainEpoch(Int64(epoch), for: name) == epoch,
              plaintext.count <= maximumSealedCount(for: name.recordType) - overhead,
              let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce,
                                            authenticating: additionalData(libraryID: libraryID, name: name, epoch: epoch)).combined
        else { throw SyncRecordError.malformed }
        return sealed
    }

    /// Opens a record's sealed bytes. A plaintext `formatVersion` above 1 is newer and is not
    /// opened; one below 1, an epoch out of range for the record type, or a sealed body over the
    /// record type's limit (`maximumSealedCount(for:)`) is refused before any decryption.
    public static func open(_ sealed: Data, key: SymmetricKey, libraryID: SyncID, name: SyncRecordName,
                            formatVersion: Int64, epoch: Int64) throws -> SyncOpened<Data> {
        guard formatVersion >= 1 else { throw SyncRecordError.malformed }
        guard formatVersion == Int64(SyncLabel.formatVersion) else { return .newer }
        let epoch = try plainEpoch(epoch, for: name)
        guard sealed.count >= overhead, sealed.count <= maximumSealedCount(for: name.recordType) else {
            throw SyncRecordError.malformed
        }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            return .current(try AES.GCM.open(box, using: key,
                                              authenticating: additionalData(libraryID: libraryID, name: name, epoch: epoch)))
        } catch {
            throw SyncRecordError.doesNotOpen
        }
    }

    /// The plaintext `epoch` field: 1 or more for items and heads, 0 for `SyncMember` records.
    /// Recovery envelope records are not sealed.
    private static func plainEpoch(_ epoch: Int64, for name: SyncRecordName) throws -> UInt32 {
        switch name {
        case .item, .head:
            guard epoch >= 1, epoch <= Int64(UInt32.max) else { throw SyncRecordError.malformed }
        case .statement, .tip:
            guard epoch == 0 else { throw SyncRecordError.malformed }
        case .recoveryEnvelope:
            throw SyncRecordError.malformed
        }
        return UInt32(epoch)
    }

    /// `B = max(4,096, smallest power of two ≥ innerCount + 4)`, or nil above the reader limit.
    public static func paddedCount(innerCount: Int) -> Int? {
        guard innerCount >= 0, innerCount <= maximumPaddedCount - 4 else { return nil }
        var size = minimumPaddedCount
        while size < innerCount + 4 { size *= 2 }
        return size
    }

    /// `u32(len(inner)) ‖ inner ‖ zero bytes`, padded to `B`.
    static func pad(_ inner: Data) throws -> Data {
        guard let size = paddedCount(innerCount: inner.count) else { throw SyncRecordError.malformed }
        var writer = ByteWriter()
        writer.appendUInt32(UInt32(inner.count))
        writer.append(inner)
        writer.append(Data(count: size - 4 - inner.count))
        return writer.data
    }

    /// The item's `inner`: `B` must be a power of two no larger than 32 MiB, minimal for the
    /// stated length, with every padding byte zero.
    static func unpad(_ plaintext: Data) throws -> Data {
        var reader = ByteReader(plaintext)
        guard let count = try? Int(reader.readUInt32()), paddedCount(innerCount: count) == plaintext.count,
              let inner = try? reader.readBytes(count), reader.readRemaining().allSatisfy({ $0 == 0 })
        else { throw SyncRecordError.malformed }
        return inner
    }

    /// Reads the format byte of a head, statement, tip or item `inner`: 1 is current, above 1 newer.
    static func format<Value>(of bytes: Data, parse: (Data) throws -> Value) throws -> SyncOpened<Value> {
        guard let format = bytes.first, format >= SyncLabel.formatVersion else { throw SyncRecordError.malformed }
        return format == SyncLabel.formatVersion ? .current(try parse(bytes)) : .newer
    }
}
