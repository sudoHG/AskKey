import CryptoKit
import Foundation

public enum SyncItemKind: UInt8, Sendable {
    case credential = 1
    case group = 2
    /// A credential branch: a concurrent version re-signed under a new item ID.
    case branch = 3
}

/// A version's cell in the specification's kind × content format × `resolves` table
/// (credential-sync spec → Items). Every other combination is refused.
public enum SyncItemMeaning: Equatable, Sendable {
    /// A credential or group version.
    case version
    /// A credential or group version naming the two concurrent versions it resolves.
    case resolution
    /// A credential tombstone.
    case deletion
    /// A resolution that deletes the credential.
    case deletingResolution
    case branch
    case branchFromDeletion
    /// A branch tombstone naming the same two digests as the resolution that closed the branch.
    case cleanup
    /// A content format above 1: only the structural rules were checked, and the reader holds
    /// the version unapplied.
    case newerContent
}

/// One signed version of a `SyncItem` record: the spec's `inner`.
///
/// ```text
/// inner = 01 | kind[1] | libraryID[16] | itemID[16] | originID[16] | writerDevice[16]
///       | writerAdmission[32] | firstEpoch[4] | writtenAt[8] | vector | resolvesCount[1]
///       | versionDigest[32] * resolvesCount | contentFormat[2] | var(content)
///       | messagePair over S("item") ‖ U
/// ```
///
/// Content is opaque here; the Vault validates it as creation does. Whether the writer's
/// admission resolves and its epoch range admits `firstEpoch` is the chain's to decide.
public struct SyncItemVersion: Hashable, Sendable {
    public static let tombstoneFormat: UInt16 = 0
    public static let contentFormat: UInt16 = 1

    public let kind: SyncItemKind
    public let libraryID: SyncID
    public let itemID: SyncID
    /// For a branch, the item ID of the original record; nil for credentials and groups.
    public let originID: SyncID?
    public let writerDevice: DeviceID
    /// The statement digest of the writer's Found or Add.
    public let writerAdmission: SyncDigest
    /// The epoch the version was first written under, never above the wrap epoch.
    public let firstEpoch: UInt32
    public let writtenAt: Date
    public let vector: SyncVersionVector
    /// Empty, or two distinct digests in ascending byte order.
    public let resolves: [SyncDigest]
    public let contentFormat: UInt16
    public let content: Data
    public let meaning: SyncItemMeaning
    /// The exact signed bytes: `U` and the message pair.
    public let bytes: Data
    /// `H(S("item digest") ‖ U)`, which the signature does not change.
    public let digest: SyncDigest

    /// `U`: the bytes up to the start of the message pair.
    public var signedBytes: Data { Data(bytes.dropLast(HybridSignature.byteCount)) }
    var signature: Data { Data(bytes.suffix(HybridSignature.byteCount)) }

    /// Parses a current-format `inner` strictly and checks every structural rule.
    public init(bytes: Data) throws {
        var reader = ByteReader(bytes)
        do {
            guard try reader.readByte() == SyncLabel.formatVersion,
                  let kind = SyncItemKind(rawValue: try reader.readByte()) else { throw SyncRecordError.malformed }
            self.kind = kind
            libraryID = try reader.readSyncID()
            itemID = try reader.readSyncID()
            let origin = try reader.readSyncID()
            writerDevice = try reader.readDeviceID()
            writerAdmission = try reader.readDigest()
            firstEpoch = try reader.readUInt32()
            writtenAt = UnixTime.date(try reader.readTime())
            vector = try SyncVersionVector(reading: &reader)
            let resolvesCount = try reader.readByte()
            guard resolvesCount == 0 || resolvesCount == 2 else { throw SyncRecordError.malformed }
            resolves = try (0..<resolvesCount).map { _ in try reader.readDigest() }
            contentFormat = try reader.readUInt16()
            content = try reader.readLengthPrefixed(maximumCount: SyncSealing.maximumPaddedCount)
            _ = try reader.readBytes(HybridSignature.byteCount)
            try reader.finish()
            guard kind == .branch || origin.isZero else { throw SyncRecordError.malformed }
            originID = kind == .branch ? origin : nil
            meaning = try Self.meaning(kind: kind, itemID: itemID, originID: originID, writer: writerDevice,
                                       firstEpoch: firstEpoch, vector: vector, resolves: resolves,
                                       contentFormat: contentFormat, content: content)
        } catch let error as SyncRecordError {
            throw error
        } catch {
            throw SyncRecordError.malformed
        }
        self.bytes = Data(bytes)
        digest = SyncLabel.hash(SyncLabel.v1("item digest"), Data(bytes.dropLast(HybridSignature.byteCount)))
    }

    /// Builds and signs a version with the identity's message keys; the identity is the writer.
    public static func make(kind: SyncItemKind, libraryID: SyncID, itemID: SyncID, originID: SyncID?,
                            writerAdmission: SyncDigest, firstEpoch: UInt32, writtenAt: Date,
                            vector: SyncVersionVector, resolves: [SyncDigest], contentFormat: UInt16,
                            content: Data, identity: any DeviceIdentity) throws -> SyncItemVersion {
        var writer = ByteWriter()
        writer.append(SyncLabel.formatVersion)
        writer.append(kind.rawValue)
        writer.append(libraryID.rawValue)
        writer.append(itemID.rawValue)
        writer.append(originID?.rawValue ?? Data(count: SyncID.byteCount))
        writer.append(identity.deviceID.rawValue)
        writer.append(writerAdmission.rawValue)
        writer.appendUInt32(firstEpoch)
        writer.appendTime(UnixTime.seconds(writtenAt))
        vector.write(to: &writer)
        guard resolves.count <= 2 else { throw SyncRecordError.malformed }
        writer.append(UInt8(resolves.count))
        resolves.forEach { writer.append($0.rawValue) }
        writer.appendUInt16(contentFormat)
        guard content.count <= SyncSealing.maximumPaddedCount else { throw SyncRecordError.malformed }
        writer.appendLengthPrefixed(content)
        // Refuse before signing anything a reader would refuse.
        _ = try SyncItemVersion(bytes: writer.data + Data(count: HybridSignature.byteCount))
        let pair = try SyncSignature.signWithMessageKey(writer.data, label: SyncLabel.v1("item"), identity: identity)
        return try SyncItemVersion(bytes: writer.data + pair)
    }

    /// The card is the writer's, and both halves of the pair verify with a low `s`.
    public func hasValidSignature(from card: DeviceCard) -> Bool {
        card.deviceID == writerDevice
            && SyncSignature.isValid(signature, label: SyncLabel.v1("item"), signedBytes: signedBytes, card: card)
    }

    /// Pads and seals this version under the wrap epoch's content key, with a fresh nonce.
    public func sealed(contentKey: SymmetricKey, wrapEpoch: UInt32) throws -> Data {
        guard firstEpoch <= wrapEpoch else { throw SyncRecordError.wrongBinding }
        return try SyncSealing.seal(SyncSealing.pad(bytes), key: contentKey, libraryID: libraryID, name: .item(itemID),
                                    epoch: wrapEpoch)
    }

    /// Opens a `SyncItem` record: the plaintext format, sealing, length prefix and padding, then
    /// the format byte of `inner`, then the record binding. Verifying the pair is the caller's,
    /// once the chain resolves the writer's admission to a card.
    public static func open(record sealed: Data, name: SyncRecordName, libraryID: SyncID, formatVersion: Int64,
                            epoch: Int64, contentKey: SymmetricKey) throws -> SyncOpened<SyncItemVersion> {
        guard case .item(let id) = name else { throw SyncRecordError.wrongBinding }
        guard case .current(let plaintext) = try SyncSealing.open(sealed, key: contentKey, libraryID: libraryID, name: name,
                                                                  formatVersion: formatVersion, epoch: epoch)
        else { return .newer }
        guard case .current(let item) = try SyncSealing.format(of: SyncSealing.unpad(plaintext), parse: Self.init(bytes:))
        else { return .newer }
        guard item.itemID == id, item.libraryID == libraryID, Int64(item.firstEpoch) <= epoch else {
            throw SyncRecordError.wrongBinding
        }
        return .current(item)
    }

    private static func meaning(kind: SyncItemKind, itemID: SyncID, originID: SyncID?, writer: DeviceID,
                                firstEpoch: UInt32, vector: SyncVersionVector, resolves: [SyncDigest],
                                contentFormat: UInt16, content: Data) throws -> SyncItemMeaning {
        guard firstEpoch >= 1, vector.counter(for: writer) >= 1,
              resolves.isEmpty || (resolves.count == 2 && resolves[0] < resolves[1]),
              originID.map({ !$0.isZero && $0 != itemID }) ?? true else { throw SyncRecordError.malformed }
        if contentFormat > Self.contentFormat { return .newerContent }
        let tombstone = contentFormat == Self.tombstoneFormat
        guard content.isEmpty == tombstone else { throw SyncRecordError.malformed }
        switch (kind, tombstone, resolves.isEmpty) {
        case (.credential, false, true), (.group, false, true): return .version
        case (.credential, false, false), (.group, false, false): return .resolution
        case (.credential, true, true): return .deletion
        case (.credential, true, false): return .deletingResolution
        case (.branch, false, true): return .branch
        case (.branch, true, true): return .branchFromDeletion
        case (.branch, true, false): return .cleanup
        case (.group, true, _), (.branch, false, false): throw SyncRecordError.malformed
        }
    }

    public static func == (lhs: SyncItemVersion, rhs: SyncItemVersion) -> Bool { lhs.bytes == rhs.bytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
}
