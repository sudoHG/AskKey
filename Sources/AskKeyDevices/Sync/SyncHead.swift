import CryptoKit
import Foundation

/// A member's `SyncHead` (credential-sync spec → Heads):
///
/// ```text
/// head = 01 | libraryID[16] | headID[16] | memberDevice[16] | memberAdmission[32]
///      | counter[8] | epoch[4] | chainPosition[4] | chainDigest[32] | writtenAt[8]
///      | versionCount[4] | (itemID[16] | vector | versionDigest[32]) * versionCount
///      | branchCount[2] | (originID[16] | branchID[16]) * branchCount
///      | messagePair over S("head") ‖ U
/// ```
///
/// Which versions and branches a head lists is the writer's to choose; whether the head ID
/// belongs to the member's admission is the chain's to decide.
public struct SyncHead: Hashable, Sendable {
    /// The newest confirmed version of one item.
    public struct Version: Hashable, Sendable {
        public let itemID: SyncID
        /// Follows the item rules except that no writer is named.
        public let vector: SyncVersionVector
        public let digest: SyncDigest

        public init(itemID: SyncID, vector: SyncVersionVector, digest: SyncDigest) {
            self.itemID = itemID
            self.vector = vector
            self.digest = digest
        }
    }

    /// An open branch the version list names.
    public struct Branch: Hashable, Sendable {
        public let originID: SyncID
        public let branchID: SyncID

        public init(originID: SyncID, branchID: SyncID) {
            self.originID = originID
            self.branchID = branchID
        }

        var key: Data { originID.rawValue + branchID.rawValue }
    }

    /// The smallest version entry: an item ID, a one-entry vector and a digest.
    private static let minimumVersionByteCount = SyncID.byteCount + 2 + SyncVersionVector.entryByteCount + SyncDigest.byteCount

    public let libraryID: SyncID
    public let headID: SyncID
    public let memberDevice: DeviceID
    public let memberAdmission: SyncDigest
    /// From the writer's counter shared by items and heads, at least 1.
    public let counter: UInt64
    /// The newest epoch the member holds; it seals the head.
    public let epoch: UInt32
    public let chainPosition: UInt32
    /// The statement at `chainPosition` on the member's chain.
    public let chainDigest: SyncDigest
    public let writtenAt: Date
    /// Sorted by item ID and unique.
    public let versions: [Version]
    /// Sorted by origin and branch ID, unique, each branch listed in `versions`.
    public let branches: [Branch]
    /// The exact signed bytes: `U` and the message pair.
    public let bytes: Data
    /// `H(S("head digest") ‖ U)`.
    public let digest: SyncDigest

    public var signedBytes: Data { Data(bytes.dropLast(HybridSignature.byteCount)) }

    /// Parses a current-format head strictly, checking each count against the bytes left
    /// before allocating, and every entry rule.
    public init(bytes: Data) throws {
        guard bytes.count <= SyncSealing.maximumPaddedCount else { throw SyncRecordError.malformed }
        var reader = ByteReader(bytes)
        do {
            guard try reader.readByte() == SyncLabel.formatVersion else { throw SyncRecordError.malformed }
            libraryID = try reader.readSyncID()
            headID = try reader.readSyncID()
            memberDevice = try reader.readDeviceID()
            memberAdmission = try reader.readDigest()
            counter = try reader.readUInt64()
            epoch = try reader.readUInt32()
            chainPosition = try reader.readUInt32()
            chainDigest = try reader.readDigest()
            writtenAt = UnixTime.date(try reader.readTime())
            let versionCount = Int(try reader.readUInt32())
            guard versionCount <= reader.remainingCount / Self.minimumVersionByteCount else { throw SyncRecordError.malformed }
            var versions = [Version]()
            versions.reserveCapacity(versionCount)
            for _ in 0..<versionCount {
                versions.append(Version(itemID: try reader.readSyncID(), vector: try SyncVersionVector(reading: &reader),
                                        digest: try reader.readDigest()))
            }
            let branchCount = Int(try reader.readUInt16())
            guard branchCount <= reader.remainingCount / (2 * SyncID.byteCount) else { throw SyncRecordError.malformed }
            let branches = try (0..<branchCount).map { _ in
                Branch(originID: try reader.readSyncID(), branchID: try reader.readSyncID())
            }
            _ = try reader.readBytes(HybridSignature.byteCount)
            try reader.finish()
            let listed = Set(versions.map(\.itemID))
            guard counter >= 1, epoch >= 1,
                  zip(versions, versions.dropFirst()).allSatisfy({ $0.itemID < $1.itemID }),
                  zip(branches, branches.dropFirst()).allSatisfy({ $0.key.lexicographicallyPrecedes($1.key) }),
                  branches.allSatisfy({ listed.contains($0.branchID) && !$0.originID.isZero && $0.originID != $0.branchID })
            else { throw SyncRecordError.malformed }
            self.versions = versions
            self.branches = branches
        } catch let error as SyncRecordError {
            throw error
        } catch {
            throw SyncRecordError.malformed
        }
        self.bytes = Data(bytes)
        digest = SyncLabel.hash(SyncLabel.v1("head digest"), Data(bytes.dropLast(HybridSignature.byteCount)))
    }

    /// Builds and signs a head with the identity's message keys, sorting both lists.
    public static func make(libraryID: SyncID, headID: SyncID, memberAdmission: SyncDigest, counter: UInt64,
                            epoch: UInt32, chainPosition: UInt32, chainDigest: SyncDigest, writtenAt: Date,
                            versions: [Version], branches: [Branch], identity: any DeviceIdentity) throws -> SyncHead {
        guard versions.count <= Int(UInt32.max), branches.count <= Int(UInt16.max) else { throw SyncRecordError.malformed }
        var writer = ByteWriter()
        writer.append(SyncLabel.formatVersion)
        writer.append(libraryID.rawValue)
        writer.append(headID.rawValue)
        writer.append(identity.deviceID.rawValue)
        writer.append(memberAdmission.rawValue)
        writer.appendUInt64(counter)
        writer.appendUInt32(epoch)
        writer.appendUInt32(chainPosition)
        writer.append(chainDigest.rawValue)
        writer.appendTime(UnixTime.seconds(writtenAt))
        writer.appendUInt32(UInt32(versions.count))
        for version in versions.sorted(by: { $0.itemID < $1.itemID }) {
            writer.append(version.itemID.rawValue)
            version.vector.write(to: &writer)
            writer.append(version.digest.rawValue)
        }
        writer.appendUInt16(UInt16(branches.count))
        branches.map(\.key).sorted { $0.lexicographicallyPrecedes($1) }.forEach { writer.append($0) }
        // Refuse before signing anything a reader would refuse.
        _ = try SyncHead(bytes: writer.data + Data(count: HybridSignature.byteCount))
        let pair = try SyncSignature.signWithMessageKey(writer.data, label: SyncLabel.v1("head"), identity: identity)
        return try SyncHead(bytes: writer.data + pair)
    }

    /// The card is the member's, and both halves of the pair verify with a low `s`.
    public func hasValidSignature(from card: DeviceCard) -> Bool {
        card.deviceID == memberDevice
            && SyncSignature.isValid(Data(bytes.suffix(HybridSignature.byteCount)), label: SyncLabel.v1("head"),
                                     signedBytes: signedBytes, card: card)
    }

    /// Seals this head under its epoch's content key, with a fresh nonce.
    public func sealed(contentKey: SymmetricKey) throws -> Data {
        try SyncSealing.seal(bytes, key: contentKey, libraryID: libraryID, name: .head(headID), epoch: epoch)
    }

    /// Opens a `SyncHead` record. Sealed bytes over 32 MiB + 28 are refused before opening. The
    /// head's ID, library and epoch must match the record's name, library and plaintext epoch.
    public static func open(record sealed: Data, name: SyncRecordName, libraryID: SyncID, formatVersion: Int64,
                            epoch: Int64, contentKey: SymmetricKey) throws -> SyncOpened<SyncHead> {
        guard case .head(let id) = name else { throw SyncRecordError.wrongBinding }
        guard case .current(let plaintext) = try SyncSealing.open(sealed, key: contentKey, libraryID: libraryID, name: name,
                                                                  formatVersion: formatVersion, epoch: epoch)
        else { return .newer }
        guard case .current(let head) = try SyncSealing.format(of: plaintext, parse: Self.init(bytes:)) else { return .newer }
        guard head.headID == id, head.libraryID == libraryID, Int64(head.epoch) == epoch else {
            throw SyncRecordError.wrongBinding
        }
        return .current(head)
    }

    public static func == (lhs: SyncHead, rhs: SyncHead) -> Bool { lhs.bytes == rhs.bytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
}
